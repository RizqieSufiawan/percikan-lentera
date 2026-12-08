extends Control
## Layar utama permainan: menghubungkan simulasi dengan peta, HUD, panel, dan kartu.

const UiKit := preload("res://scripts/ui/ui_kit.gd")

var _news_by_trigger: Dictionary = {}
var _bubble_timer: float = 0.0
var _mission_labels: Dictionary = {}
var _guide_index: int = 0

@onready var map: MapView = %MapView
@onready var province_panel: PanelContainer = %ProvincePanel
@onready var upgrade_panel: PanelContainer = %UpgradePanel
@onready var modal: Control = %Modal
@onready var ticker: PanelContainer = %Ticker
@onready var access_bar: SegmentBar = %AccessBar
@onready var resistance_bar: ResistanceBar = %ResistanceBar
@onready var bubble_layer: Control = %Bubbles
@onready var feed: PanelContainer = %FeedPanel


func _ready() -> void:
	Game.ensure_game()
	var sim := Game.sim
	for n in Game.db.news:
		_news_by_trigger[n.trigger] = n
	sim.changed.connect(_refresh)
	sim.news.connect(_on_news)
	sim.event_triggered.connect(_on_event)
	sim.offer_triggered.connect(_on_offer)
	sim.kkn_ended.connect(_on_kkn_ended)
	sim.milestone_reached.connect(_on_milestone)
	sim.city_celebrated.connect(_on_city_celebrated)
	_build_toasts()
	for panel_name in ["StatsPanel", "MissionPanel", "FeedPanel"]:
		_make_collapsible(get_node(panel_name))
	sim.game_ended.connect(_on_game_ended)
	map.build()
	map.province_clicked.connect(_select_province)
	map.village_clicked.connect(_select_village_on_map)
	# Klik laut = bersihkan layar: tutup panel kanan dan hapus sorotan.
	map.empty_clicked.connect(func(): province_panel.hide())
	province_panel.visibility_changed.connect(func():
		if not province_panel.visible:
			map.set_selected(&"")
		_update_province_tab())
	# Kartu popup mengubah tata letak layar: lihat _update_popup_declutter.
	modal.visibility_changed.connect(_update_popup_declutter)
	_build_province_tab()
	_build_speed_buttons()
	_build_legend()
	_build_missions()
	_style_stats_panel()
	%UpgradeBtn.pressed.connect(func(): Audio.sfx(&"click"); upgrade_panel.open())
	%MenuBtn.pressed.connect(_open_menu)
	%NextBtn.pressed.connect(func(): Game.step_turn())
	%NextBtn.visible = Game.db.config.turn_based_mode
	%CommunityName.text = sim.community_name
	Audio.music(&"game")
	# Panel kanan tidak dibuka otomatis: pemain mengklik wilayahnya sendiri (petunjuk langkah 1).
	map.set_selected(sim.start_province)
	sim.auto_build_focus = sim.start_province
	_build_reveal()
	_welfare_row()
	_build_progress_rows()
	_refresh()
	if Game.just_loaded:
		Game.just_loaded = false
		toast.call_deferred("Permainan dimuat: %s." % sim.date_text())
	else:
		_show_start_card.call_deferred()
	# Tombol debug hanya aktif saat dijalankan dari editor / build debug.
	if OS.is_debug_build():
		add_child(preload("res://scripts/ui/debug_tools.gd").new())


func _show_start_card() -> void:
	var sim := Game.sim
	var p := Game.db.get_province(sim.start_province)
	var e := Game.db.get_energy(sim.start_energy)
	feed.push(Game.db.ui.feed_start, "Tim KKN tiba di %s" % p.display_name, "%s  |  %s" % [p.display_name, sim.date_text()],
		"Tim %s membawa %s." % [sim.community_name, e.display_name])
	modal.show_card("KKN Tematik Dimulai", null,
		"Tim %s tiba di %s membawa %s.\n\nKamu punya %d minggu sebelum tim pulang. Pastikan desa tetap menyala setelah kalian pergi." % [sim.community_name, p.display_name, e.display_name, Game.db.config.kkn_ticks],
		"Spasi = jeda, 1/2/3 = kecepatan, U = pohon upgrade, Tab = lipat/buka panel, Esc = menu & panduan.", ["Mulai"])


func _process(delta: float) -> void:
	if _outro_t >= 0.0:
		_process_outro(delta)
		return
	_update_hints(delta)
	_mission_wait = maxf(0.0, _mission_wait - delta)
	if _missions_pending():
		_refresh_missions()
	_combo_time = maxf(0.0, _combo_time - delta)
	_update_popup_declutter()
	_fit_panels()
	_sync_map_village()
	if not Game.is_running():
		return
	_bubble_timer += delta * Game.speed
	if _bubble_timer >= Game.db.config.bubble_interval:
		_bubble_timer = 0.0
		_spawn_bubble()


func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey and event.pressed and not event.echo):
		return
	if _outro_t >= 0.0:
		# Tandai dulu: _finish_outro bisa langsung pindah ke layar akhir (node ini keluar dari pohon,
		# get_viewport() jadi null).
		get_viewport().set_input_as_handled()
		_finish_outro(false)
		return
	# Esc juga menutup: menu jeda = Lanjut, panduan = tutup.
	if event.keycode == KEY_ESCAPE and modal.is_busy():
		var t: String = modal.current_title()
		if t == "Jeda":
			modal._on_button(0)
		elif t.begins_with("Panduan"):
			modal.dismiss()
		get_viewport().set_input_as_handled()
		return
	if modal.is_busy():
		return
	# Selama tutorial menyorot sesuatu, tombol pintas lain ditahan (kecuali U untuk membuka Pohon
	# Upgrade saat itu yang diarahkan, dan Esc untuk menu).
	if _spotlight and _spotlight.visible and event.keycode != KEY_U and event.keycode != KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		return
	match event.keycode:
		KEY_SPACE:
			Game.set_speed(0 if Game.speed > 0 else 1)
		KEY_1:
			Game.set_speed(1)
		KEY_2:
			Game.set_speed(2)
		KEY_3:
			Game.set_speed(3)
		KEY_TAB:
			toggle_all_panels()
		KEY_U:
			if upgrade_panel.visible:
				upgrade_panel.close()
			else:
				upgrade_panel.open()
		KEY_ESCAPE:
			if upgrade_panel.visible:
				upgrade_panel.close()
			else:
				_open_menu()


# ---------------------------------------------------------------- HUD

func _refresh() -> void:
	var sim := Game.sim
	var cfg := Game.db.config
	# Angka desa nyata (Podes 2024), bukan jumlah kloter.
	%LitLabel.text = "Rapuh %s" % Simulation.ribu(sim.desa_lit())
	%IndepLabel.text = "Mandiri %s" % Simulation.ribu(sim.desa_independent())
	%FossilLabel.text = "Fosil %s" % Simulation.ribu(sim.desa_fossil())
	%DarkLabel.text = "Gelap %s" % Simulation.ribu(sim.desa_dark())
	access_bar.set_values(sim.desa_independent(), sim.desa_lit(), sim.desa_fossil(), sim.desa_dark(), cfg.win_access)
	_refresh_progress_rows()
	resistance_bar.set_values(sim.blue, sim.red)
	%ResistanceLabel.text = "%d%%" % int(sim.total_resistance())
	%DateLabel.text = sim.date_text()
	%StageLabel.text = "Tahap %d: %s" % [sim.stage, _stage_name(sim.stage)]
	%PointsLabel.text = "Poin Dukungan: %d" % int(sim.points)  # angka per bulan ditambah di _refresh_tooltips()
	%MoneyBar.value = sim.money
	%WelfareBar.value = sim.welfare
	%CommunityBar.value = sim.community_average()
	_refresh_tooltips()
	map.refresh()
	_refresh_legend()
	_update_reveal()
	province_panel.refresh()
	upgrade_panel.refresh()
	_refresh_missions()


## Tooltip HUD: dari mana didapat, dipakai untuk apa, apa yang terjadi kalau habis.
## Angka pemasukan dihitung per bulan dari keadaan sekarang.
func _refresh_tooltips() -> void:
	var sim := Game.sim
	var cfg := Game.db.config
	var per_month := 4.33 / maxf(1.0, float(sim.weeks_of(1)))
	var b := sim.income_breakdown()
	var p_total: float = (b["p_kkn"] + b["p_desa"] + b["p_komunitas"]) * per_month
	for row: Control in [$StatsPanel/VBox/PointsRow, $StatsPanel/VBox/MoneyRow, _welfare_row(),
			$TopPanel/VBox/ResRow, access_bar]:
		row.mouse_filter = Control.MOUSE_FILTER_PASS
	var m_total: float = (b["m_dasar"] + b["m_mandiri"]) * per_month
	# Pemasukan per bulan langsung terlihat di HUD; kursor "?" menandakan ada penjelasan.
	%PointsLabel.text = "Poin Dukungan: %d" % int(sim.points)
	_points_rate.text = "+%s/bln" % ("%.1f" % p_total).replace(".", ",")
	$StatsPanel/VBox/MoneyRow/Label.text = "Ekonomi +%s/bln" % ("%.1f" % m_total).replace(".", ",")
	for row: Control in [$StatsPanel/VBox/PointsRow, $StatsPanel/VBox/MoneyRow, _welfare_row()]:
		row.mouse_default_cursor_shape = Control.CURSOR_HELP
	$StatsPanel/VBox/PointsRow.tooltip_text = "Poin +%.1f/bln dari %s.\nUntuk upgrade & warga membangun." % [p_total, "tim KKN" if sim.kkn_active else "desa bersih & Komunitas"]
	$StatsPanel/VBox/MoneyRow.tooltip_text = "Ekonomi +%.1f/bln. Untuk upgrade mahal.\nNol terlalu lama = kalah." % m_total
	_welfare_row().tooltip_text = "Kesejahteraan warga. Naik saat desa dapat listrik.\nHabis = kalah."
	$TopPanel/VBox/ResRow.tooltip_text = "Biru: Ragu Warga %d.  Merah: Kepentingan Lama %d.\n100%% = kalah." % [int(sim.blue), int(sim.red)]
	resistance_bar.tooltip_text = $TopPanel/VBox/ResRow.tooltip_text
	access_bar.tooltip_text = "Hijau Mandiri, kuning Rapuh, coklat Fosil, nila Gelap.\nMenang: semua desa bersih sebelum %d." % cfg.deadline_year


## Kesejahteraan dipindah ke panel atas, di bawah Resistensi: dua-duanya syarat kalah.
func _welfare_row() -> HBoxContainer:
	var row: HBoxContainer = get_node_or_null("TopPanel/VBox/WelfareRow")
	if row == null:
		row = $StatsPanel/VBox/WelfareRow
		row.reparent($TopPanel/VBox, false)
		$TopPanel/VBox.move_child(row, $TopPanel/VBox/ResRow.get_index() + 1)
		var label: Label = row.get_node("Label")
		label.text = "Kesejahteraan"
		label.custom_minimum_size.x = 0
		row.get_node("Icon").custom_minimum_size = Vector2(16, 16)
		row.get_node("Icon").texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
		var bar: ProgressBar = row.get_node("WelfareBar")
		bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return row


## Hierarki teks panel kiri (playtest: tidak jelas mana yang penting):
##   nama tim (judul) > Poin dan Ekonomi (terang) > tanggal, tahap, laju per bulan (redup).
var _points_rate: Label


func _style_stats_panel() -> void:
	%DateLabel.add_theme_color_override("font_color", Palette.MUTED)
	%StageLabel.modulate = Color.WHITE
	%StageLabel.add_theme_color_override("font_color", Palette.LIT.darkened(0.15))
	%PointsLabel.add_theme_color_override("font_color", Palette.CREAM)
	_points_rate = Label.new()
	_points_rate.add_theme_font_size_override("font_size", 16)
	_points_rate.add_theme_color_override("font_color", Palette.MUTED)
	_points_rate.mouse_filter = Control.MOUSE_FILTER_IGNORE
	$StatsPanel/VBox/PointsRow.add_child(_points_rate)
	# Jarak kecil sebelum baris Poin supaya terpisah dari tanggal/tahap.
	$StatsPanel/VBox.add_theme_constant_override("separation", 2)


func _stage_name(stage: int) -> String:
	return ["", "KKN", "Pasca-KKN", "Menyebar", "Perhatian Pemerintah", "Jaringan Antar-Desa", "Gerakan Nasional"][stage]


func _build_speed_buttons() -> void:
	var group := ButtonGroup.new()
	var buttons := [%PauseBtn, %Speed1Btn, %Speed2Btn, %Speed3Btn]
	for i in buttons.size():
		var b: Button = buttons[i]
		b.toggle_mode = true
		b.button_group = group
		b.pressed.connect(func(): Game.set_speed(i))
		b.visible = not Game.db.config.turn_based_mode
	# Metode (bukan lambda) supaya sambungan otomatis putus saat layar game ditutup.
	Game.speed_changed.connect(_on_speed_changed)
	buttons[Game.speed].button_pressed = true


func _on_speed_changed(s: int) -> void:
	var buttons := [%PauseBtn, %Speed1Btn, %Speed2Btn, %Speed3Btn]
	buttons[s].button_pressed = true


# ---------------------------------------------------------------- legenda warna peta

const LEGEND_SHORT := {&"plts": "PLTS", &"mikrohidro": "Mikrohidro", &"biomassa": "Biomassa", &"angin": "Angin", &"panas_bumi": "Panas bumi"}
var _legend_items: Dictionary = {}  # id energi -> HBoxContainer


## Baris warna energi di panel atas. Hanya energi yang sudah dibuka yang tampil.
func _build_legend() -> void:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 10)
	row.tooltip_text = "Warna peta = energi yang dipakai kloter itu.\nBergaris = rapuh (belum dirawat warga), penuh = mandiri.\nCoklat = listrik fosil, nila = masih ada warga tanpa listrik.\nEnergi baru muncul di sini saat dibuka lewat Pohon Upgrade."
	row.mouse_filter = Control.MOUSE_FILTER_PASS
	for e in Game.db.energies:
		var item := HBoxContainer.new()
		item.add_theme_constant_override("separation", 3)
		item.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var sw := ColorRect.new()
		sw.color = e.color
		sw.custom_minimum_size = Vector2(10, 10)
		sw.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		sw.mouse_filter = Control.MOUSE_FILTER_IGNORE
		item.add_child(sw)
		var l := Label.new()
		l.text = LEGEND_SHORT.get(e.id, e.display_name)
		l.add_theme_font_size_override("font_size", 16)
		l.mouse_filter = Control.MOUSE_FILTER_IGNORE
		item.add_child(l)
		row.add_child(item)
		_legend_items[e.id] = item
	var note := Label.new()
	note.text = "garis = rapuh, penuh = mandiri"
	note.add_theme_font_size_override("font_size", 16)
	note.add_theme_color_override("font_color", Palette.MUTED)
	note.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(note)
	# Legenda peta tidak berhubungan dengan bar mekanik: dipindah ke panel sendiri di atas bar
	# kecepatan (bawah tengah), dekat peta yang dijelaskannya.
	var panel := PanelContainer.new()
	panel.name = "LegendPanel"
	panel.mouse_filter = Control.MOUSE_FILTER_PASS
	panel.modulate.a = 0.92
	panel.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	panel.offset_top = $BottomBar.offset_top - 8.0
	panel.offset_bottom = $BottomBar.offset_top - 4.0
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	panel.add_child(row)
	add_child(panel)
	move_child(panel, $BottomBar.get_index())
	for id in Game.sim.energies:
		_known_energies[id] = true
	_refresh_legend()


func _refresh_legend() -> void:
	for id in _legend_items:
		var owned: bool = Game.sim.energies.has(id)
		_legend_items[id].visible = owned
		if owned and not _known_energies.has(id):
			_known_energies[id] = true
			var e := Game.db.get_energy(id)
			if e:
				toast("Energi baru terbuka: %s. Warnanya sekarang muncul di peta dan legenda." % e.display_name, e.color)


# ---------------------------------------------------------------- bangun otomatis

var _auto_btn: Button


func _build_auto_button() -> void:
	_auto_btn = Button.new()
	_auto_btn.toggle_mode = true
	_auto_btn.focus_mode = Control.FOCUS_NONE
	_auto_btn.custom_minimum_size = Vector2(0, 40)
	_auto_btn.tooltip_text = ("Bangun otomatis (B): warga membangun kloter berikutnya sendiri saat Poin cukup.\n" +
		"Hanya di wilayah yang Komunitasnya minimal %d, energi dipilih yang paling cocok dengan ciri desa.\n" +
		"Warga hanya meniru tetangga dekat (paling jauh 2 kloter dari pembangkit yang sudah menyala).\n" +
		"Wilayah yang sedang kamu pilih didahulukan. Matikan jika ingin menabung Poin untuk upgrade.") % int(Game.db.config.auto_build_min_community)
	_auto_btn.toggled.connect(_set_auto_build)
	var hbox: HBoxContainer = %UpgradeBtn.get_parent()
	hbox.add_child(_auto_btn)
	hbox.move_child(_auto_btn, %UpgradeBtn.get_index())
	_auto_btn.set_pressed_no_signal(Game.sim.auto_build)
	_update_auto_text()


func _set_auto_build(on: bool) -> void:
	Audio.sfx(&"click")
	Game.auto_build = on
	Game.sim.auto_build = on
	_update_auto_text()


func toggle_auto_build() -> void:
	if not _auto_btn.visible:
		return
	_auto_btn.button_pressed = not _auto_btn.button_pressed


func _update_auto_text() -> void:
	_auto_btn.text = "Otomatis: Nyala" if Game.sim.auto_build else "Otomatis: Mati"


## Pelacak misi: tiap misi masuk dengan bergeser dari kiri, kilau, dan suara. Misi yang selesai
## berkedip hijau sebentar lalu menghilang, supaya daftar hanya berisi yang masih perlu dikerjakan.
var _mission_done_label: Label
var _mission_wait := 0.4  # detik setelah layar dibuka (kartu pembuka muncul sedikit terlambat)


func _build_missions() -> void:
	var list: VBoxContainer = %MissionList
	list.add_theme_constant_override("separation", 4)
	%KknTimeLabel.add_theme_color_override("font_color", Palette.MUTED)
	for m in Game.db.missions:
		var row := MarginContainer.new()
		row.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var l := RichTextLabel.new()
		l.bbcode_enabled = true
		l.fit_content = true
		l.scroll_active = false
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.add_theme_font_size_override("normal_font_size", 16)
		l.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(l)
		var overlay := Control.new()
		overlay.clip_contents = true
		overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(overlay)
		var shine := ColorRect.new()
		shine.color = Color(1, 0.95, 0.75, 0.0)
		shine.size = Vector2(22, 64)
		shine.position = Vector2(-30, 0)
		shine.mouse_filter = Control.MOUSE_FILTER_IGNORE
		overlay.add_child(shine)
		row.visible = false
		list.add_child(row)
		_mission_labels[m.id] = {"row": row, "label": l, "shine": shine, "data": m, "state": &"new"}
	_mission_done_label = Label.new()
	_mission_done_label.text = "Semua misi selesai!"
	_mission_done_label.add_theme_font_size_override("font_size", 16)
	_mission_done_label.add_theme_color_override("font_color", Palette.INDEPENDENT)
	_mission_done_label.visible = false
	list.add_child(_mission_done_label)


func _missions_pending() -> bool:
	if modal.is_busy() or _mission_wait > 0.0 or not Game.sim.kkn_active:
		return false
	for id in _mission_labels:
		if _mission_labels[id]["state"] == &"new":
			return true
	return false


func _mission_text(m: MissionData, done: bool) -> String:
	if done:
		return "[color=#7be495][x] %s[/color]" % m.text
	# Spasi tak terputus: "+3 P" tidak terpotong ke baris baru.
	return "[color=#f5ebd1][ ] %s[/color]\u00a0\u00a0[color=#ffc440]+%d\u00a0P[/color]" % [m.text, int(m.reward_points)]


func _shine(e: Dictionary, color: Color, delay: float) -> void:
	var shine: ColorRect = e["shine"]
	var row: Control = e["row"]
	var t := shine.create_tween()
	t.tween_interval(delay)
	t.tween_callback(func():
		shine.size.y = row.size.y
		shine.position.x = -30.0
		shine.color = color)
	t.tween_property(shine, "position:x", row.size.x + 10.0, 0.5).set_trans(Tween.TRANS_SINE)
	t.tween_callback(func(): shine.color.a = 0.0)


func _animate_mission_in(e: Dictionary, delay: float) -> void:
	var row: MarginContainer = e["row"]
	row.visible = true
	row.modulate.a = 0.0
	row.add_theme_constant_override("margin_left", 48)
	var t := row.create_tween()
	t.tween_interval(delay)
	t.tween_callback(func(): Audio.sfx(&"news"))
	t.set_parallel(true)
	t.tween_property(row, "modulate:a", 1.0, 0.3)
	t.tween_method(func(v: float): row.add_theme_constant_override("margin_left", int(v)), 48.0, 0.0, 0.4).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	_shine(e, Color(1, 0.95, 0.75, 0.5), delay + 0.3)


func _animate_mission_done(e: Dictionary) -> void:
	var row: MarginContainer = e["row"]
	Audio.sfx(&"point")
	_shine(e, Color(0.6, 1.0, 0.7, 0.45), 0.0)
	var t := row.create_tween()
	t.tween_interval(2.2)
	t.tween_property(row, "modulate:a", 0.0, 0.4)
	t.tween_callback(func():
		row.visible = false
		e["state"] = &"gone"
		_refresh_missions())


func _refresh_missions() -> void:
	var sim := Game.sim
	%MissionPanel.visible = sim.kkn_active and not _tutorial_hides_left()
	if not sim.kkn_active:
		return
	%KknTimeLabel.text = "Sisa masa KKN: %d minggu" % sim.kkn_weeks_left()
	var delay := 0.0
	var any_left := false
	for id in _mission_labels:
		var e: Dictionary = _mission_labels[id]
		var m: MissionData = e["data"]
		var done := sim.completed_missions.has(id)
		var label: RichTextLabel = e["label"]
		match e["state"]:
			&"new":
				if modal.is_busy() or _mission_wait > 0.0:
					any_left = true
					continue  # tunggu kartu pembuka ditutup supaya animasinya terlihat
				if done:
					e["state"] = &"gone"  # sudah selesai sebelum disimpan: tidak perlu tampil
				else:
					label.text = _mission_text(m, false)
					e["state"] = &"active"
					_animate_mission_in(e, delay)
					delay += 0.25
			&"active":
				if done:
					label.text = _mission_text(m, true)
					e["state"] = &"done"
					_animate_mission_done(e)
		if e["state"] != &"gone":
			any_left = true
	_mission_done_label.visible = not any_left


## Klik sel kloter di peta: buka wilayahnya dan pilih kloter itu di panel kanan.
func _select_village_on_map(id: StringName, index: int) -> void:
	province_panel.select_village(index)


var _shown_village := [&"", -2]


## Sorot di peta kloter yang sedang dipilih di panel kanan.
func _sync_map_village() -> void:
	var pid: StringName = province_panel.province_id if province_panel.visible else &""
	var idx: int = province_panel.village_index if province_panel.visible else -1
	if pid != _shown_village[0] or idx != _shown_village[1]:
		_shown_village = [pid, idx]
		map.set_selected_village(pid, idx)


func _select_province(id: StringName) -> void:
	Game.sim.auto_build_focus = id
	_last_province = id
	map.set_selected(id)
	province_panel.show_province(id)


# ---------------------------------------------------------------- layar saat kartu popup terbuka
# Playtest: kartu popup bertabrakan dengan kartu "Peristiwa" dan panel wilayah. Selama kartu popup
# terbuka, keduanya disembunyikan (dikembalikan lagi setelah kartu ditutup) dan latar diredupkan
# lebih kuat, supaya yang dibaca hanya masalah, kesiapan, dan pilihannya.

var _popup_active := false
var _popup_province: StringName = &""


## Dipanggil saat tampilnya kartu berubah DAN tiap frame (murah): event membuka panel wilayahnya
## sendiri, jadi menyembunyikan sekali saja tidak cukup.
func _update_popup_declutter() -> void:
	var busy: bool = modal.is_busy()
	if busy:
		if not _popup_active:
			_popup_active = true
			_popup_province = province_panel.province_id if province_panel.visible else &""
		if feed.visible:
			feed.hide()
		if province_panel.visible:
			province_panel.hide()
		# Tab panel wilayah di tepi kanan ikut disembunyikan (panelnya mungkin sudah tertutup).
		if _province_tab and _province_tab.visible:
			_province_tab.hide()
		return
	if not _popup_active:
		return
	_popup_active = false
	_apply_reveal()
	if _popup_province != &"" and Game.sim != null and Game.sim.provinces.has(_popup_province):
		province_panel.show_province(_popup_province)
		map.set_selected(_popup_province)
	_popup_province = &""
	_update_province_tab()


# ---------------------------------------------------------------- tab panel wilayah
# Saat panel kanan tertutup, sebuah tab kecil menempel di tepi kanan layar. Klik tab = panel
# wilayah terakhir yang dibuka meluncur masuk lagi (awal permainan: wilayah awal tim KKN).

const PANEL_SLIDE := 0.22
var _province_tab: Button
var _province_tab_label: Label
var _last_province: StringName = &""
var _panel_base := Vector2.ZERO  # offset_left, offset_right panel wilayah saat diam


func _build_province_tab() -> void:
	_panel_base = Vector2(province_panel.offset_left, province_panel.offset_right)
	_province_tab = Button.new()
	_province_tab.focus_mode = Control.FOCUS_NONE
	_province_tab.tooltip_text = "Buka lagi panel wilayah"
	_province_tab.set_anchors_preset(Control.PRESET_CENTER_RIGHT)
	_province_tab.custom_minimum_size = Vector2(36, 160)
	_province_tab.offset_left = -36
	_province_tab.offset_right = 6  # sedikit masuk ke balik tepi layar, seperti tab laci
	# Di atas tengah layar (laut utara Papua), supaya tidak menutupi Papua dan gelembung di sana.
	_province_tab.offset_top = -250
	_province_tab.offset_bottom = -90
	_province_tab.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_province_tab.pressed.connect(_open_last_province)
	add_child(_province_tab)
	move_child(_province_tab, province_panel.get_index())
	# Teks tegak (dibaca dari bawah ke atas) di dalam tab.
	_province_tab_label = Label.new()
	_province_tab_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_province_tab_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_province_tab_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_province_tab_label.theme_type_variation = &"HudTitle"
	_province_tab_label.size = Vector2(124, 22)
	_province_tab_label.pivot_offset = Vector2(62, 11)
	_province_tab_label.rotation = -PI / 2.0
	_province_tab_label.position = Vector2(17 - 62, 92 - 11)
	_province_tab.add_child(_province_tab_label)
	var arrow := Label.new()
	arrow.text = "<"
	arrow.mouse_filter = Control.MOUSE_FILTER_IGNORE
	arrow.add_theme_color_override("font_color", Palette.LIT)
	arrow.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	arrow.position = Vector2(0, 8)
	arrow.size = Vector2(32, 18)
	_province_tab.add_child(arrow)
	_update_province_tab.call_deferred()


func _update_province_tab() -> void:
	if _province_tab == null:
		return
	var id := _last_province if _last_province != &"" else Game.sim.start_province
	var st: Simulation.ProvinceState = Game.sim.provinces.get(id)
	_province_tab_label.text = st.data.short_name if st else "Wilayah"
	var want: bool = not province_panel.visible and _outro_t < 0.0 and not modal.is_busy()
	if want and not _province_tab.visible:
		# Tab muncul meluncur dari tepi kanan.
		_province_tab.visible = true
		_province_tab.modulate.a = 0.0
		var tw := _province_tab.create_tween()
		tw.tween_property(_province_tab, "modulate:a", 1.0, PANEL_SLIDE)
	elif not want:
		_province_tab.visible = false


func _open_last_province() -> void:
	Audio.sfx(&"click")
	var id := _last_province if _last_province != &"" else Game.sim.start_province
	if id == &"" or not Game.sim.provinces.has(id):
		return
	_select_province(id)
	# Panel meluncur masuk dari kanan.
	var base_l := _panel_base.x
	var base_r := _panel_base.y
	province_panel.offset_left = base_l + 300.0
	province_panel.offset_right = base_r + 300.0
	var tw := province_panel.create_tween().set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	tw.tween_property(province_panel, "offset_left", base_l, PANEL_SLIDE)
	tw.parallel().tween_property(province_panel, "offset_right", base_r, PANEL_SLIDE)


# ---------------------------------------------------------------- berita, event, tawaran

func _on_news(trigger: StringName, ctx: Dictionary) -> void:
	match trigger:
		&"village_lit", &"province_first_lit", &"seed_ignited":
			Audio.sfx(&"lit")
		&"village_independent", &"province_independent":
			Audio.sfx(&"independent")
		&"village_down":
			Audio.sfx(&"dark")
		&"red_high", &"offer_target_failed":
			Audio.sfx(&"warning")
		&"mission_done":
			Audio.sfx(&"buy")
		_:
			if String(trigger).begins_with("stage_"):
				Audio.sfx(&"stage")
	if trigger == &"kkn_end":
		return  # punya kartu sendiri (_on_kkn_ended)
	var n: NewsData = _news_by_trigger.get(trigger)
	if n == null:
		return
	var text := n.headline.format(ctx)
	if n.image:
		var where: String = ctx["province"] if ctx["province"] != "" else "Nusantara"
		var short := n.feed_title.format(ctx) if n.feed_title != "" else text
		feed.push(n.image, short, "%s  |  %s" % [where, Game.sim.date_text()], text)
	if n.important and Game.news_popups_enabled:
		Audio.sfx(&"news")
		var where: String = ctx["province"] if ctx["province"] != "" else "Nusantara"
		modal.show_card("Berita Penting", n.image if n.image else n.icon, text, "%s  |  %s" % [where, Game.sim.date_text()], ["Lanjut"])
	else:
		ticker.push(text, n.icon)


func _on_event(e: EventData, province_id: StringName) -> void:
	Audio.sfx(&"event")
	var ctx := {"province": "Nusantara", "island": "", "village": Game.sim.event_village_name(e)}
	var p := Game.db.get_province(province_id)
	if p:
		var origin := Game.sim.event_origin_name(e)
		ctx["province"] = origin if origin != "" else p.display_name
		ctx["island"] = p.island.display_name
		_select_province(province_id)
		var t: Array = Game.sim.event_targets.get(e.id, [])
		if t.size() >= 2 and t[1] >= 0:
			province_panel.select_village(t[1])
	var title := ("BENCANA: " if e.is_disaster else "") + e.title
	feed.push(e.image, title, "%s, %s  |  %s" % [ctx["village"], ctx["province"], Game.sim.date_text()], e.body.format(ctx))
	if e.auto_resolve:
		# Tiga pilihan (playtest: pemain ingin ikut menentukan hasil). Kesiapan dari upgrade dan
		# Komunitas tetap jadi dasar peluang; Poin atau Ekonomi bisa dipakai untuk menaikkannya.
		var sim := Game.sim
		var body: String = e.body.format(ctx) + "\n\nKesiapan warga: %d%%. Bagaimana kamu menghadapinya?" % int(sim.event_readiness(e, province_id) * 100.0)
		var names := ["Serahkan ke warga", "Tim siaga: -%d Poin" % int(Game.db.config.event_points_cost),
			"Dana darurat: -%d Ekonomi" % int(Game.db.config.event_money_cost)]
		var labels: Array = []
		var blocked: Array = []
		for i in Simulation.EVENT_CHOICES:
			var why := sim.event_choice_block(i)
			labels.append("%s\n%s" % [names[i], why if why != "" else "Peluang %d%%" % int(sim.event_choice_chance(e, province_id, i) * 100.0)])
			if why != "":
				blocked.append(i)
		modal.show_card(title, e.image, body, e.fact, labels,
			func(i: int):
				var r: Dictionary = sim.resolve_event(e, province_id, i)
				var out: String = ("BERHASIL. " if r["success"] else "GAGAL. ") + r["text"]
				if not r["success"]:
					var helps: Array[String] = sim.event_helpers(e)
					if not helps.is_empty():
						out += "\nUpgrade yang membantu lain kali: %s." % ", ".join(helps)
				modal.show_card("Hasil: " + e.title, null, out, "", ["Lanjut"]),
			blocked, true)
		return
	modal.show_card(title, e.image, e.body.format(ctx), e.fact, [e.option_a.label, e.option_b.label],
		func(i: int):
			var result := Game.sim.answer_event(e, province_id, i)
			modal.show_card("Hasil", null, result, "", ["Lanjut"]),
		[], true)


func _on_offer(o: GovOfferData) -> void:
	Audio.sfx(&"offer")
	var lines: Array[String] = [o.body, ""]
	lines.append("Jika diterima:")
	lines.append("- Ekonomi +%d, Poin +%d" % [int(o.money), int(o.points)])
	if o.airplane_islands >= 99:
		lines.append("- Rute pesawat ke semua pulau")
	elif o.airplane_islands > 0:
		lines.append("- Rute pesawat ke %d pulau" % o.airplane_islands)
	if o.target_villages > 0:
		lines.append("- Target: %d kloter desa baru berenergi bersih dalam %d minggu (gagal = Resistensi merah naik)" % [o.target_villages, Game.sim.weeks_of(o.target_ticks)])
	lines.append("")
	lines.append("Jika ditolak: tawaran bisa datang lagi nanti, isinya mengikuti kondisimu saat itu.")
	feed.push(o.image, "Tawaran: " + o.title, "Pemerintah  |  " + Game.sim.date_text(), o.body)
	var tier_names := {&"rapuh": "Kondisi rapuh", &"biasa": "Kondisi biasa", &"lancar": "Kondisi lancar"}
	modal.show_card("Tawaran Pemerintah: " + o.title, o.image, "\n".join(lines),
		"Skor Kelayakan: %d (%s)" % [int(Game.sim.eligibility_score()), tier_names.get(o.tier, "")], ["Terima", "Tolak"],
		func(i: int):
			var result := Game.sim.answer_offer(o, i == 0)
			modal.show_card("Pemerintah", null, result, "", ["Lanjut"]))


## Tonggak waktu: tonggak besar (2030, 2045, 2060) = popup yang menjeda; tonggak kecil = notifikasi.
## Permainan selalu berlanjut.
func _on_milestone(m: MilestoneData, report: Dictionary) -> void:
	Audio.sfx(&"news")
	var text := Game.sim.milestone_text(m, report)
	var img: Texture2D = m.image if m.image else Game.db.ui.end_win
	feed.push(img, "Tonggak: " + m.title, "Nusantara  |  " + Game.sim.date_text(), text)
	if m.major:
		modal.show_card("Tonggak: " + m.title, img, text, m.source, ["Lanjut"], Callable(), [], true)
	else:
		var r_ok: bool = report.get("on_track", false)
		toast(Game.sim.milestone_short(m, report), Palette.INDEPENDENT if r_ok else Palette.LIT)


## Perayaan kecil saat ibu kota provinsi "beralih": sebagian besar desa di provinsinya sudah bersih.
func _on_city_celebrated(city: String, province: String, share: float) -> void:
	Audio.sfx(&"independent")
	map.celebrate_origin(province)
	var text := "%s merayakan! %d%% desa di %s kini memakai energi bersih." % [city, roundi(share * 100), province]
	toast(text, Palette.INDEPENDENT)
	ticker.push(text, null)


# ---------------------------------------------------------------- panel yang bisa dilipat

var _collapsibles: Array[PanelContainer] = []


## Menambah tombol -/+ di baris pertama panel. Saat dilipat, hanya baris pertama yang tampil,
## supaya peta di belakangnya terlihat. Tab = lipat/buka semua panel.
func _make_collapsible(panel: PanelContainer) -> void:
	var vbox: VBoxContainer = panel.get_child(0)
	var first: Control = vbox.get_child(0)
	var row: HBoxContainer
	if first is HBoxContainer:
		row = first
	else:
		row = HBoxContainer.new()
		vbox.add_child(row)
		vbox.move_child(row, 0)
		first.reparent(row)
		first.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var btn := Button.new()
	btn.text = "-"
	btn.tooltip_text = "Lipat / buka panel (Tab = semua)"
	btn.focus_mode = Control.FOCUS_NONE
	btn.custom_minimum_size = Vector2(20, 18)
	btn.add_theme_font_size_override("font_size", 16)
	btn.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	# Tombol kecil: margin isi tema dikurangi supaya baris judul panel tidak ikut tinggi.
	for st in ["normal", "hover", "pressed", "disabled"]:
		var sb: StyleBox = btn.get_theme_stylebox(st).duplicate()
		sb.content_margin_top = 0
		sb.content_margin_bottom = 0
		sb.content_margin_left = 4
		sb.content_margin_right = 4
		btn.add_theme_stylebox_override(st, sb)
	btn.pressed.connect(func(): _set_collapsed(panel, not panel.get_meta("collapsed", false)))
	row.add_child(btn)
	panel.set_meta("toggle", btn)
	panel.set_meta("full_offsets", Vector4(panel.offset_left, panel.offset_top, panel.offset_right, panel.offset_bottom))
	panel.mouse_filter = Control.MOUSE_FILTER_PASS
	_collapsibles.append(panel)


func _set_collapsed(panel: PanelContainer, collapsed: bool) -> void:
	Audio.sfx(&"click")
	panel.set_meta("collapsed", collapsed)
	var vbox: VBoxContainer = panel.get_child(0)
	for i in range(1, vbox.get_child_count()):
		vbox.get_child(i).visible = not collapsed
	if not collapsed:
		_apply_reveal()
	var btn: Button = panel.get_meta("toggle")
	btn.text = "+" if collapsed else "-"
	var full: Vector4 = panel.get_meta("full_offsets")
	if not collapsed:
		panel.offset_top = full.y
		panel.offset_bottom = full.w
		_relayout_left.call_deferred()
		return
	# Lipat ke tinggi minimum; panel yang menempel di bawah layar menyusut ke bawah.
	var h := panel.get_combined_minimum_size().y
	if panel.anchor_top >= 1.0:
		panel.offset_top = full.w - h
	else:
		panel.offset_bottom = full.y + h
	_relayout_left.call_deferred()


## Panel Misi selalu menempel tepat di bawah panel statistik (dilipat atau tidak).
func _relayout_left() -> void:
	var stats: PanelContainer = $StatsPanel
	var mission: PanelContainer = $MissionPanel
	var h := mission.offset_bottom - mission.offset_top
	if mission.get_meta("collapsed", false):
		h = mission.get_combined_minimum_size().y
	else:
		var full: Vector4 = mission.get_meta("full_offsets")
		h = full.w - full.y
	mission.offset_top = stats.offset_bottom + 8.0
	mission.offset_bottom = mission.offset_top + h


func toggle_all_panels() -> void:
	var any_open := false
	for p in _collapsibles:
		if not p.get_meta("collapsed", false):
			any_open = true
	for p in _collapsibles:
		_set_collapsed(p, any_open)
	if any_open:
		province_panel.hide()


# ---------------------------------------------------------------- bar kemajuan per mekanik
# Panel atas berisi satu baris per mekanik, semuanya dengan susunan sama:
#   nama | bar | angka | akibatnya (singkat)
#   Energi bersih  (tujuan utama, 100% = menang)
#   Mandiri        (muncul setelah desa pertama menyala)
#   Resistensi, Kesejahteraan (muncul setelah tim KKN pulang)

const ROW_NAME_W := 116.0
const ROW_VALUE_W := 44.0
const TOP_HALF_W := 230.0
const BAR_EMPTY := Color(0.15, 0.15, 0.22)
const WELFARE_COLOR := Color(0.93, 0.52, 0.64)
var _clean_row: HBoxContainer
var _clean_bar: SegmentBar
var _clean_value: Label
var _indep_row: HBoxContainer
var _indep_bar: SegmentBar
var _indep_value: Label


func _row_label(text: String, color: Color, width: float, align := HORIZONTAL_ALIGNMENT_LEFT) -> Label:
	var l := Label.new()
	l.text = text
	l.custom_minimum_size.x = width
	l.horizontal_alignment = align
	l.add_theme_font_size_override("font_size", 16)
	l.add_theme_color_override("font_color", color)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return l


func _make_bar_row(title: String, color: Color, hint: String) -> Array:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	row.mouse_filter = Control.MOUSE_FILTER_PASS
	row.mouse_default_cursor_shape = Control.CURSOR_HELP
	var sw := ColorRect.new()
	sw.color = color
	sw.custom_minimum_size = Vector2(12, 12)
	sw.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	sw.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var icon_box := CenterContainer.new()
	icon_box.custom_minimum_size = Vector2(16, 16)
	icon_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	icon_box.add_child(sw)
	row.add_child(icon_box)
	row.add_child(_row_label(title, Palette.CREAM, ROW_NAME_W))
	var bar := SegmentBar.new()
	bar.rest_color = BAR_EMPTY
	bar.custom_minimum_size = Vector2(0, 12)
	bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bar.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(bar)
	var value := _row_label("0%", color, ROW_VALUE_W, HORIZONTAL_ALIGNMENT_RIGHT)
	row.add_child(value)
	row.tooltip_text = hint
	return [row, bar, value]


func _gap() -> Control:
	var c := Control.new()
	c.custom_minimum_size.x = 6
	c.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return c


## Menyamakan baris Resistensi dan Kesejahteraan (dari scene) dengan susunan baris baru.
func _restyle_scene_row(row: HBoxContainer, name_label: Label, bar: Control, value: Label, hint: String) -> void:
	row.add_theme_constant_override("separation", 6)
	name_label.custom_minimum_size.x = ROW_NAME_W
	name_label.add_theme_color_override("font_color", Palette.CREAM)
	bar.custom_minimum_size.y = 12
	if value:
		value.custom_minimum_size.x = ROW_VALUE_W
	else:
		value = _row_label("", Palette.CREAM, ROW_VALUE_W, HORIZONTAL_ALIGNMENT_RIGHT)
		value.name = "Value"
		row.add_child(value)
	row.tooltip_text = hint


func _build_progress_rows() -> void:
	var vbox: VBoxContainer = $TopPanel/VBox
	var at := access_bar.get_index()
	# Panel ramping (playtest: terlalu lebar), selebar bar kecepatan di bawah.
	var top: Control = $TopPanel
	top.offset_left = -TOP_HALF_W
	top.offset_right = TOP_HALF_W
	var a := _make_bar_row("Energi bersih", Palette.LIT, "Menang saat semua desa (100%) memakai energi bersih.")
	_clean_row = a[0]
	_clean_bar = a[1]
	_clean_value = a[2]
	vbox.add_child(_clean_row)
	vbox.move_child(_clean_row, at + 1)
	var b := _make_bar_row("Desa Mandiri", Palette.INDEPENDENT, "")
	_indep_row = b[0]
	_indep_bar = b[1]
	_indep_value = b[2]
	vbox.add_child(_indep_row)
	vbox.move_child(_indep_row, at + 2)
	_indep_row.visible = false
	var res: HBoxContainer = $TopPanel/VBox/ResRow
	_restyle_scene_row(res, res.get_node("ResText"), resistance_bar, %ResistanceLabel, "Kalah jika Resistensi mencapai 100%.")
	var wr := _welfare_row()
	var wbar: ProgressBar = wr.get_node("WelfareBar")
	wbar.show_percentage = false
	wbar.add_theme_stylebox_override("fill", UiKit.box(WELFARE_COLOR, WELFARE_COLOR, 0, 0, 0))
	wbar.add_theme_stylebox_override("background", UiKit.box(BAR_EMPTY, Palette.CREAM * Color(1, 1, 1, 0.4), 1, 0, 0))
	_restyle_scene_row(wr, wr.get_node("Label"), wr.get_node("WelfareBar"), null, "Kalah jika Kesejahteraan turun ke 0%.")
	wr.get_node("Value").add_theme_color_override("font_color", WELFARE_COLOR)
	# Judul panel: "Nusantara" + jumlah desa bersih di kanan.
	_simple_label.add_theme_color_override("font_color", Palette.MUTED)


## Warna angka: biasa, kuning saat >= 60% menuju kalah, merah saat >= 80%.
static func _danger_color(toward_loss: float, normal: Color) -> Color:
	if toward_loss >= 80.0:
		return Palette.RED.lightened(0.25)
	if toward_loss >= 60.0:
		return Palette.LIT
	return normal


static func _pct_text(part: float, total: float) -> String:
	if total <= 0.0 or part <= 0.0:
		return "0%"
	var p := 100.0 * part / total
	if p < 1.0:
		return "<1%"
	return "%d%%" % floori(p)


func _refresh_progress_rows() -> void:
	if _clean_row == null:
		return
	var sim := Game.sim
	var indep := sim.desa_independent()
	var lit := sim.desa_lit()
	var total := indep + lit + sim.desa_fossil() + sim.desa_dark()
	var clean := indep + lit
	_clean_bar.set_values(0, clean, 0, total - clean, -1.0)
	_clean_value.text = _pct_text(clean, total)
	_indep_bar.set_values(indep, 0, 0, total - indep, -1.0)
	_indep_value.text = _pct_text(indep, total)
	var wv: Label = _welfare_row().get_node("Value")
	wv.text = "%d%%" % roundi(sim.welfare)
	wv.add_theme_color_override("font_color", _danger_color(100.0 - sim.welfare, WELFARE_COLOR))
	%ResistanceLabel.add_theme_color_override("font_color", _danger_color(sim.total_resistance(), Palette.CREAM))
	_clean_row.tooltip_text = "Desa yang memakai energi bersih: %s dari %s.\nMandiri %s, Rapuh %s, Fosil %s, Gelap %s.\nMenang: semua desa bersih sebelum %d." % [
		Simulation.ribu(clean), Simulation.ribu(total), Simulation.ribu(indep), Simulation.ribu(lit),
		Simulation.ribu(sim.desa_fossil()), Simulation.ribu(sim.desa_dark()), Game.db.config.deadline_year]
	_indep_row.tooltip_text = "Desa Mandiri dirawat warganya sendiri, jadi tidak padam lagi.\nDesa Rapuh jadi Mandiri saat Komunitas wilayahnya mencapai %d." % roundi(Game.db.config.independence_threshold)


# ---------------------------------------------------------------- tampilan bertahap
# Supaya awal permainan tidak penuh angka: panel dan angka muncul saat mulai relevan.
#   Awal      : tanggal, Poin, Ekonomi, misi KKN, dan satu kalimat ringkas di panel atas.
#   Desa pertama menyala : statistik desa, bar akses, Komunitas, kabar terbaru.
#   KKN selesai          : Kesejahteraan dan Resistensi (Ragu Warga + Kepentingan Lama).

var _reveal_ready := false
var _reveal_lit := false
var _reveal_post_kkn := false
var _simple_label: Label
var _known_energies: Dictionary = {}
var _pulse_tween: Tween


func _build_reveal() -> void:
	_simple_label = Label.new()
	_simple_label.add_theme_font_size_override("font_size", 16)
	_simple_label.add_theme_color_override("font_color", Palette.MUTED)
	_simple_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	%LitLabel.get_parent().add_child(_simple_label)


func _update_reveal() -> void:
	var sim := Game.sim
	var lit := _reveal_lit or sim.total_on() > 0 or int(sim.counters.get(&"lit_ever", 0)) > 0
	var post := _reveal_post_kkn or not sim.kkn_active
	var changed := not _reveal_ready or lit != _reveal_lit or post != _reveal_post_kkn
	if _reveal_ready and lit and not _reveal_lit:
		Audio.sfx(&"point")
		if Game.sim.counters.has(LESSONS_OFF):
			toast("Desa pertama menyala! Warga sekitar mulai ikut membangun sendiri.")
		_queue_lesson.call_deferred(&"lit", func(up: bool): return Rect2() if up or not _indep_row.visible else _indep_row.get_global_rect())
	if _reveal_ready and post and not _reveal_post_kkn:
		if Game.sim.counters.has(LESSONS_OFF):
			toast("Panel baru di atas: Resistensi (100% = kalah) dan Kesejahteraan (habis = kalah).", Palette.INDEPENDENT)
		_queue_lesson.call_deferred(&"post_kkn", func(up: bool): return Rect2() if up else $TopPanel/VBox/ResRow.get_global_rect().merge(_welfare_row().get_global_rect()))
	_reveal_ready = true
	_reveal_lit = lit
	_reveal_post_kkn = post
	var total := sim.desa_independent() + sim.desa_lit() + sim.desa_fossil() + sim.desa_dark()
	_simple_label.text = "%s / %s desa" % [Simulation.ribu(sim.desa_independent() + sim.desa_lit()), Simulation.ribu(total)]
	_update_upgrade_pulse()
	if changed:
		_apply_reveal()


## Menyembunyikan/menampilkan baris sesuai tahap. Baris di panel yang sedang dilipat tetap tersembunyi.
func _apply_reveal() -> void:
	if not _reveal_ready:
		return
	var lit := _reveal_lit
	var post := _reveal_post_kkn
	# Bar desa & angkanya tampil sejak awal (pemain langsung melihat seberapa banyak yang fosil/gelap).
	# Panel atas: satu bar per mekanik (playtest: bar campuran empat warna sulit dipahami).
	for n: Control in [%IndepLabel, %LitLabel, %FossilLabel, %DarkLabel, access_bar]:
		n.visible = false
	_simple_label.visible = true
	_clean_row.visible = true
	_indep_row.visible = lit
	# Komunitas tampil per wilayah di peta (bar kecil di bawah label), bukan di panel kiri.
	$StatsPanel/VBox/CommunityRow.visible = false
	_welfare_row().visible = post
	# Kartu "Peristiwa" ikut disembunyikan selama kartu popup terbuka (lihat _update_popup_declutter).
	feed.visible = lit and not modal.is_busy()
	if _auto_btn:
		_auto_btn.visible = lit
	$TopPanel/VBox/ResRow.visible = post


## Panel statistik dan panel atas selalu setinggi isinya (baris bisa muncul/hilang kapan saja),
## lalu panel Misi ditempel tepat di bawah panel statistik. Dipanggil tiap frame; murah.
func _fit_panels() -> void:
	var stats: PanelContainer = $StatsPanel
	var bottom := stats.offset_top + stats.get_combined_minimum_size().y
	if not is_equal_approx(stats.offset_bottom, bottom):
		stats.offset_bottom = bottom
		if stats.has_meta("full_offsets") and not stats.get_meta("collapsed", false):
			var full: Vector4 = stats.get_meta("full_offsets")
			stats.set_meta("full_offsets", Vector4(full.x, full.y, full.z, bottom))
	var top: PanelContainer = $TopPanel
	var top_bottom := top.offset_top + top.get_combined_minimum_size().y
	if not is_equal_approx(top.offset_bottom, top_bottom):
		top.offset_bottom = top_bottom
	var mission: PanelContainer = $MissionPanel
	if not is_equal_approx(mission.offset_top, bottom + 8.0):
		_relayout_left()


## Tombol Pohon Upgrade berkedip selama pemain belum pernah membeli upgrade padahal sudah mampu.
func _update_upgrade_pulse() -> void:
	var sim := Game.sim
	var want := false
	if int(sim.counters.get(&"upgrades_bought", 0)) == 0 and not upgrade_panel.visible:
		for u in Game.db.upgrades:
			if sim.upgrade_state(u) == "":
				want = true
				break
	var btn: Button = %UpgradeBtn
	if want and _pulse_tween == null:
		_pulse_tween = create_tween().set_loops()
		_pulse_tween.tween_property(btn, "modulate", Color(1.7, 1.45, 0.6), 0.55).set_trans(Tween.TRANS_SINE)
		_pulse_tween.tween_property(btn, "modulate", Color.WHITE, 0.55).set_trans(Tween.TRANS_SINE)
	elif not want and _pulse_tween != null:
		_pulse_tween.kill()
		_pulse_tween = null
		btn.modulate = Color.WHITE


# ---------------------------------------------------------------- notifikasi kecil (toast)

var _toast_box: VBoxContainer
const TOAST_SECONDS := 4.5
const TOAST_MAX := 3


func _build_toasts() -> void:
	# Tengah atas, tepat di bawah panel Nusantara: petunjuk awal (jika ada), lalu notifikasi kecil.
	var stack := VBoxContainer.new()
	stack.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stack.add_theme_constant_override("separation", 6)
	add_child(stack)
	# Di bawah panel upgrade dan kartu popup supaya tidak menutupi keduanya.
	var below: Node = get_node_or_null("UpgradeDim")
	if below == null:
		below = modal
	move_child(stack, below.get_index())
	stack.anchor_left = 0.5
	stack.anchor_right = 0.5
	stack.offset_left = -260.0
	stack.offset_right = 260.0
	stack.offset_top = 132.0
	stack.offset_bottom = 132.0
	_hint_stack = stack
	_spotlight = Spotlight.new()
	_spotlight.visible = false
	add_child(_spotlight)
	move_child(_spotlight, stack.get_index())
	_build_hints(stack)
	_toast_box = VBoxContainer.new()
	_toast_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_toast_box.add_theme_constant_override("separation", 6)
	stack.add_child(_toast_box)


# ---------------------------------------------------------------- tutorial

## Tutorial berlapis:
## - Langkah UTAMA (menit pertama): campuran langkah PENJELASAN (permainan dijeda, ada tombol
##   "Lanjut", bagian yang dibahas disorot) dan langkah AKSI (pemain melakukan sesuatu).
## - PELAJARAN susulan: penjelasan sekali jalan saat sesuatu baru muncul (desa pertama menyala,
##   tim KKN pulang). Disimpan di sim.counters supaya tidak berulang setelah memuat permainan.
## Tombol x menutup semuanya (tutorial dan pelajaran susulan).

var _hint_panel: PanelContainer
var _hint_stack: VBoxContainer
var _spotlight: Spotlight
var _hint_label: Label
var _hint_next: Button
var _hint_step: int = 0
var _hint_timer: float = 0.0
var _hint_check: float = 0.0
var _hint_ack := false
var _main_active := false
var _lessons: Array = []  # [{text, target}] antre


func _step(text: String, target: Callable, done: Callable = Callable()) -> Dictionary:
	return {"text": text, "target": target, "done": done, "info": not done.is_valid()}


func _rect_of(path: String) -> Callable:
	return func(_up: bool) -> Rect2:
		var n := get_node_or_null(path) as Control
		return n.get_global_rect() if n and n.is_visible_in_tree() else Rect2()


var _steps_cache: Array = []


func _hint_steps() -> Array:
	if not _steps_cache.is_empty():
		return _steps_cache
	var sim := Game.sim
	var cfg := Game.db.config
	var n := 8
	# Tutorial ringkas: hanya hal yang dibutuhkan di menit pertama (Poin, Ekonomi, misi, wilayah,
	# upgrade). Komunitas/Mandiri dan Resistensi diperkenalkan nanti, saat mulai relevan (LESSONS).
	_steps_cache = [
		_step("1/%d  TUJUAN: semua desa Indonesia memakai energi bersih sebelum %d. Penuhi bar ini." % [n, cfg.deadline_year],
			func(_up: bool): return _clean_row.get_global_rect() if _clean_row and _clean_row.is_visible_in_tree() else Rect2()),
		_step("2/%d  POIN DUKUNGAN dipakai untuk membeli upgrade. Selama KKN, Poin datang dari tim KKN tiap minggu." % n,
			_rect_of("StatsPanel/VBox/PointsRow")),
		_step("3/%d  EKONOMI dipakai untuk upgrade yang mahal. Ekonomi habis terlalu lama = kalah." % n,
			_rect_of("StatsPanel/VBox/MoneyRow")),
		_step("4/%d  MISI KKN: tim KKN pulang setelah %d minggu. Selesaikan misi untuk Poin tambahan." % [n, cfg.kkn_ticks],
			_rect_of("MissionPanel")),
		_step("5/%d  Klik wilayahmu yang disorot di peta." % n,
			func(up: bool): return Rect2() if up else map.province_rect(sim.start_province),
			func(): return province_panel.visible),
		_step("6/%d  KLOTER = kelompok desa nyata. Tiap kloter cocok untuk energi tertentu. Energi yang tidak cocok sering gagal." % n,
			_rect_of("ProvincePanel")),
		_step("7/%d  Buka POHON UPGRADE (U) dan beli satu upgrade." % n,
			func(up: bool): return Rect2() if up else %UpgradeBtn.get_global_rect(),
			func(): return int(sim.counters.get(&"upgrades_bought", 0)) >= 1),
		_step("8/%d  WAKTU: Jeda dan 1x-3x mengatur kecepatan. Esc = menu dan Panduan." % n,
			_speed_target),
	]
	return _steps_cache


func _energy_tab_target(up_open: bool) -> Rect2:
	if not up_open:
		return %UpgradeBtn.get_global_rect()
	var tabs: TabContainer = upgrade_panel.tabs
	if tabs.current_tab == 0:
		return Rect2()
	var bar := tabs.get_tab_bar()
	var r := bar.get_tab_rect(0)
	return Rect2(bar.global_position + r.position, r.size)


func _speed_target(up_open: bool) -> Rect2:
	if up_open:
		return Rect2()
	var r: Rect2 = $BottomBar/HBox/PauseBtn.get_global_rect()
	return r.merge($BottomBar/HBox/Speed3Btn.get_global_rect())


## Pelajaran susulan (sekali per permainan).
const LESSONS := {
	&"lit": "DESA PERTAMA MENYALA! Desa tetangga yang energinya cocok akan ikut membangun sendiri.\nBar baru: DESA MANDIRI. Desa Rapuh bisa padam lagi. Desa jadi Mandiri saat Komunitas wilayahnya penuh (upgrade Edukasi & Warga).",
	&"post_kkn": "TIM KKN PULANG. Poin sekarang datang dari desa bersih.\nBar baru: RESISTENSI (100% = kalah) dan KESEJAHTERAAN (0% = kalah).",
}


func owned_upgrade_count() -> int:
	return Game.sim.owned_upgrades.size()


func _owns_energy_branch() -> bool:
	for id in Game.sim.owned_upgrades:
		var u := Game.db.get_upgrade(id)
		if u and u.category == UpgradeData.Category.ENERGY and u.unlock_energy == &"":
			return true
	return false


## Langkah tutorial disimpan di sim.counters (ikut tersimpan), jadi memuat permainan tidak
## mengulang tutorial: lanjut dari langkah terakhir, atau tidak muncul jika sudah selesai/ditutup.
const TUTORIAL_KEY := &"tutorial_step"
const TUTORIAL_DONE := 99
const LESSONS_OFF := &"lessons_off"


func _build_hints(_parent: Control) -> void:
	if Game.sim == null:
		return
	var saved_step := int(Game.sim.counters.get(TUTORIAL_KEY, 0))
	if Game.sim.tick_count > Game.db.config.kkn_ticks or saved_step >= _hint_steps().size():
		return
	_main_active = true
	_hint_step = saved_step
	_show_hint()


func _ensure_hint_panel() -> void:
	if _hint_panel:
		return
	_hint_panel = PanelContainer.new()
	var style := UiKit.box(Color(0.12, 0.1, 0.03, 0.96), Palette.LIT, 2, 4, 10)
	_hint_panel.add_theme_stylebox_override("panel", style)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 6)
	_hint_panel.add_child(col)
	var row := HBoxContainer.new()
	col.add_child(row)
	_hint_label = Label.new()
	_hint_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_hint_label.custom_minimum_size = Vector2(470, 0)
	_hint_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_hint_label.add_theme_font_size_override("font_size", 16)
	row.add_child(_hint_label)
	var close := Button.new()
	close.text = "x"
	close.tooltip_text = "Tutup semua petunjuk"
	close.focus_mode = Control.FOCUS_NONE
	close.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	close.pressed.connect(_close_hints)
	row.add_child(close)
	_hint_next = Button.new()
	_hint_next.text = "Lanjut"
	_hint_next.focus_mode = Control.FOCUS_NONE
	_hint_next.custom_minimum_size = Vector2(110, 30)
	_hint_next.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_hint_next.pressed.connect(func():
		Audio.sfx(&"click")
		_hint_ack = true
		_hint_check = 1.0)
	col.add_child(_hint_next)
	_hint_stack.add_child(_hint_panel)
	_hint_stack.move_child(_hint_panel, 0)


func _close_hints() -> void:
	Game.sim.counters[TUTORIAL_KEY] = TUTORIAL_DONE
	Game.sim.counters[LESSONS_OFF] = 1
	_main_active = false
	_lessons.clear()
	_free_hint_panel()


func _free_hint_panel() -> void:
	Game.release(&"tutorial")
	if _hint_panel:
		_hint_panel.queue_free()
		_hint_panel = null


## Langkah yang sedang tampil: pelajaran susulan didahulukan, lalu langkah utama.
func _current_hint() -> Dictionary:
	if not _lessons.is_empty():
		return _lessons[0]
	if _main_active:
		var steps := _hint_steps()
		if _hint_step < steps.size():
			return steps[_hint_step]
	return {}


func _show_hint() -> void:
	var cur := _current_hint()
	if cur.is_empty():
		_free_hint_panel()
		return
	_ensure_hint_panel()
	_hint_ack = false
	_hint_label.text = cur["text"]
	_hint_next.visible = cur["info"]
	# Langkah penjelasan menjeda permainan supaya pemain sempat membaca.
	if cur["info"]:
		Game.hold(&"tutorial")
	else:
		Game.release(&"tutorial")


## Antrekan pelajaran susulan (sekali per permainan).
func _queue_lesson(id: StringName, target: Callable) -> void:
	var sim := Game.sim
	var key := StringName("lesson_" + String(id))
	if sim.counters.has(key) or sim.counters.has(LESSONS_OFF):
		return
	sim.counters[key] = 1
	_lessons.append(_step(LESSONS[id], target))
	_show_hint()


func _update_hints(delta: float) -> void:
	_update_spotlight()
	if _hint_panel == null:
		return
	_hint_check += delta
	var cur := _current_hint()
	if not cur.is_empty() and not cur["info"]:
		_hint_timer += delta
	if _hint_check < 0.25:
		return
	_hint_check = 0.0
	var advanced := false
	while true:
		cur = _current_hint()
		if cur.is_empty():
			break
		var ok: bool = _hint_ack if cur["info"] else cur["done"].call()
		if not ok:
			break
		_hint_ack = false
		_hint_timer = 0.0
		_hint_v0 = province_panel.village_index
		advanced = true
		if not _lessons.is_empty():
			_lessons.pop_front()
		else:
			_hint_step += 1
			Game.sim.counters[TUTORIAL_KEY] = _hint_step
			if _hint_step >= _hint_steps().size():
				_main_active = false
				Game.sim.counters[TUTORIAL_KEY] = TUTORIAL_DONE
	if advanced:
		Audio.sfx(&"point")
		_show_hint()


## Panel kiri disembunyikan hanya saat langkah AKSI di peta (supaya tidak menutupi wilayah
## awal seperti Aceh). Saat langkah penjelasan panel tetap tampil karena sedang dibahas.
func _tutorial_hides_left() -> bool:
	var cur := _current_hint()
	return not cur.is_empty() and not cur["info"]


## Sorotan tutorial: redupkan layar kecuali hal yang dituju langkah petunjuk sekarang.
## Saat Pohon Upgrade terbuka, petunjuk dipindah ke atas panel itu supaya tetap terbaca.
func _update_spotlight() -> void:
	if _hint_stack == null:
		return
	var up_open := upgrade_panel.visible
	var busy: bool = modal.is_busy()
	var hide_left := _tutorial_hides_left()
	$StatsPanel.visible = not hide_left
	%MissionPanel.visible = not hide_left and Game.sim.kkn_active
	# Urutan lapisan: HUD < sorotan < petunjuk < (panel upgrade) < kartu popup.
	# Saat panel upgrade terbuka: panel upgrade < sorotan < petunjuk < kartu popup.
	if up_open != _hint_layer_up:
		_hint_layer_up = up_open
		if up_open:
			_place_after(_spotlight, upgrade_panel)
			_place_after(_hint_stack, _spotlight)
		else:
			var below: Node = get_node_or_null("UpgradeDim")
			_place_before(_hint_stack, below if below else modal)
			_place_before(_spotlight, _hint_stack)
	# Tepat di bawah panel atas (yang tingginya berubah saat baris baru muncul).
	_hint_stack.offset_top = 4.0 if up_open else $TopPanel.offset_bottom + 8.0
	# Notifikasi kecil disembunyikan selama Pohon Upgrade terbuka supaya tidak menutupi judulnya.
	if _toast_box:
		_toast_box.visible = not up_open
	_hint_stack.offset_bottom = _hint_stack.offset_top
	if _hint_panel == null or busy:
		_spotlight.set_hole(Rect2())
		return
	var cur := _current_hint()
	_spotlight.set_hole(cur["target"].call(up_open) if not cur.is_empty() else Rect2())


var _hint_layer_up := false
var _hint_v0 := -1


func _place_after(node: Node, ref: Node) -> void:
	var i := ref.get_index()
	move_child(node, i if node.get_index() < i else i + 1)


func _place_before(node: Node, ref: Node) -> void:
	var i := ref.get_index()
	move_child(node, i - 1 if node.get_index() < i else i)


## Notifikasi kecil yang tidak menjeda permainan, hilang sendiri setelah beberapa detik.
func toast(text: String, accent: Color = Palette.LIT) -> void:
	if _toast_box == null:
		return
	while _toast_box.get_child_count() >= TOAST_MAX:
		var old := _toast_box.get_child(0)
		_toast_box.remove_child(old)
		old.queue_free()
	var panel := PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var style := UiKit.box(Color(0.08, 0.09, 0.2, 0.92), accent, 2, 4, 8)
	panel.add_theme_stylebox_override("panel", style)
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.custom_minimum_size = Vector2(500, 0)
	label.add_theme_font_size_override("font_size", 16)
	panel.add_child(label)
	_toast_box.add_child(panel)
	var tw := panel.create_tween()
	tw.tween_interval(TOAST_SECONDS)
	tw.tween_property(panel, "modulate:a", 0.0, 0.6)
	tw.tween_callback(panel.queue_free)


func _on_kkn_ended(lost: int) -> void:
	var text := "Enam bulan berlalu. Tim mahasiswa pulang ke kampus.\n\n"
	if lost > 0:
		text += "%s desa padam karena tidak ada warga yang cukup terlatih untuk merawatnya.\n\n" % Simulation.ribu(lost)
	else:
		text += "Semua desa tetap menyala. Warga yang kamu latih mulai mengambil alih.\n\n"
	text += "Desa kuning sekarang berstatus RAPUH: berlistrik, tapi belum ada warga yang mampu merawatnya. Desa menjadi MANDIRI (hijau) saat Komunitas wilayahnya mencapai 45. Komunitas tumbuh sendiri di wilayah berenergi bersih, dan lebih cepat dengan upgrade Edukasi & Warga.\n\n"
	text += "Mulai sekarang Poin Dukungan hanya datang dari komunitas warga.\n\nTarget: semua desa berenergi bersih sebelum %d. Kepentingan lama makin kuat setiap tahun." % Game.db.config.deadline_year
	var n: NewsData = _news_by_trigger.get(&"kkn_end")
	if n and n.image:
		feed.push(n.image, "KKN selesai, tim pulang" + (" (%s desa padam)" % Simulation.ribu(lost) if lost > 0 else ""), "Nusantara  |  " + Game.sim.date_text(), text)
	modal.show_card("KKN Selesai", null, text, "Waktu sekarang berjalan lebih cepat.", ["Lanjut"])


## Penutup sebelum layar akhir: peta dibiarkan tampil beberapa detik (dengan kembang api bila menang)
## supaya pemain bisa menikmati hasil kerjanya. Klik atau tombol apa saja untuk langsung lanjut.
const OUTRO_SECONDS := 12.0
const OUTRO_MIN_SKIP := 1.5
var _outro: Control
var _outro_t := -1.0
var _outro_fw_cd := 0.0
var _outro_origins: Array[String] = []
var _outro_hint: Label


func _on_game_ended(result: StringName) -> void:
	# Simpanan otomatis ditandai selesai supaya tombol Lanjutkan tidak membuka permainan yang sudah tamat.
	Game.save_game(Game.AUTO_SLOT)
	upgrade_panel.close()
	modal.clear_all()
	# Peta dan bar atas memakai keadaan terakhir (sebelum panel lain disembunyikan).
	_refresh()
	map.refresh()
	if _hint_panel:
		_hint_panel.hide()
	if _spotlight:
		_spotlight.hide()
	for n in ["StatsPanel", "MissionPanel", "ProvincePanel", "FeedPanel", "BottomBar", "LegendPanel", "Ticker", "Bubbles"]:
		get_node(n).hide()
	if _province_tab:
		_province_tab.hide()
	if _toast_box:
		_toast_box.hide()
	# Asal kloter yang sudah berenergi bersih: tempat kembang api diluncurkan.
	var seen := {}
	for st: Simulation.ProvinceState in Game.sim.provinces.values():
		for v in st.villages:
			if v.is_clean() and not seen.has(v.origin()):
				seen[v.origin()] = true
				_outro_origins.append(v.origin())
	_build_outro(result)
	_outro_t = 0.0


func _build_outro(result: StringName) -> void:
	var win := result == &"win"
	_outro = Control.new()
	_outro.set_anchors_preset(Control.PRESET_FULL_RECT)
	_outro.mouse_filter = Control.MOUSE_FILTER_STOP
	_outro.gui_input.connect(func(e: InputEvent):
		if e is InputEventMouseButton and e.pressed:
			_finish_outro(false))
	add_child(_outro)
	move_child(_outro, modal.get_index())
	var box := VBoxContainer.new()
	box.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	box.grow_horizontal = Control.GROW_DIRECTION_BOTH
	box.grow_vertical = Control.GROW_DIRECTION_BEGIN
	box.offset_bottom = -36
	box.alignment = BoxContainer.ALIGNMENT_END
	box.add_theme_constant_override("separation", 4)
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_outro.add_child(box)
	var panel := PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(panel)
	var col := VBoxContainer.new()
	col.alignment = BoxContainer.ALIGNMENT_CENTER
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(col)
	var title := Label.new()
	title.theme_type_variation = &"PixelTitle"
	title.add_theme_font_size_override("font_size", 36)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_color_override("font_color", Palette.LIT if win else Palette.MUTED)
	match result:
		&"win": title.text = "Nusantara Menyala!"
		&"timeout": title.text = "Waktu Habis"
		_: title.text = "Lampu Padam"
	col.add_child(title)
	var sub := Label.new()
	sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	sub.text = "%s  |  %s dari %s desa memakai energi bersih" % [Game.sim.date_text(),
		Simulation.ribu(Game.sim.desa_on()), Simulation.ribu(Game.sim.desa_total())]
	col.add_child(sub)
	_outro_hint = Label.new()
	_outro_hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_outro_hint.add_theme_color_override("font_color", Palette.MUTED)
	col.add_child(_outro_hint)
	panel.modulate.a = 0.0
	panel.create_tween().tween_property(panel, "modulate:a", 1.0, 0.8)


func _process_outro(delta: float) -> void:
	_outro_t += delta
	var left := ceili(OUTRO_SECONDS - _outro_t)
	_outro_hint.text = "Klik untuk melihat hasil  ·  %d" % maxi(left, 0)
	# Kembang api di kota-kota yang sudah berenergi bersih (hanya saat menang).
	if Game.sim.result == &"win" and not _outro_origins.is_empty():
		_outro_fw_cd -= delta
		if _outro_fw_cd <= 0.0:
			_outro_fw_cd = randf_range(0.5, 0.9)
			map.celebrate_origin(_outro_origins[randi() % _outro_origins.size()])
	if _outro_t >= OUTRO_SECONDS:
		_finish_outro(true)


## force: lewati batas waktu minimum (dipakai saat waktu habis dan oleh tes otomatis).
func _finish_outro(force: bool) -> void:
	if _outro_t < 0.0 or (not force and _outro_t < OUTRO_MIN_SKIP):
		return
	_outro_t = -1.0
	Game.goto("end")


func skip_outro() -> void:
	_finish_outro(true)


# ---------------------------------------------------------------- gelembung aksi

const BUBBLE_TEX := {
	"lentera": preload("res://assets/map/bubble_lentera.png"),
	"ide": preload("res://assets/map/bubble_ide.png"),
	"emas": preload("res://assets/map/bubble_emas.png"),
}
var _combo := 0
var _combo_time := 0.0


## Gelembung muncul di atas kloter yang sudah berenergi bersih (warga desa itu ingin terlibat).
## Tiga jenis: lentera (Poin), ide warga (Komunitas wilayah naik), bintang emas (langka, Poin 3x,
## melayang lebih cepat). Klik beruntun dalam beberapa detik memberi combo.
## Alas gelembung: piringan gelap berbingkai krem + bayangan jatuh, supaya gelembung kuning
## tetap menonjol di atas wilayah yang sudah menyala kuning/toska (masukan playtest).
static var _backing_tex: Texture2D
static var _shadow_tex: Texture2D


static func _disc_texture(fill: Color, ring: Color) -> Texture2D:
	# Grid seni 11x11 (1 piksel seni = 4 piksel layar), lingkaran berpiksel.
	var n := 11
	var img := Image.create(n, n, false, Image.FORMAT_RGBA8)
	var c := (n - 1) / 2.0
	for y in n:
		for x in n:
			var d := Vector2(x - c, y - c).length()
			if d <= 4.6:
				img.set_pixel(x, y, fill)
			elif d <= 5.6:
				img.set_pixel(x, y, ring)
	return ImageTexture.create_from_image(img)


func _add_bubble_backing(b: Control) -> void:
	if _backing_tex == null:
		_backing_tex = _disc_texture(Color(Palette.NIGHT, 0.82), Color(Palette.CREAM, 0.95))
		_shadow_tex = _disc_texture(Color(0, 0, 0, 0.5), Color(0, 0, 0, 0.5))
	for k in 2:
		var t := TextureRect.new()
		t.texture = _shadow_tex if k == 0 else _backing_tex
		t.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		t.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		t.size = Vector2(44, 44)
		t.position = Vector2(-7, -7) + (Vector2(0, 4) if k == 0 else Vector2.ZERO)
		t.show_behind_parent = true
		t.mouse_filter = Control.MOUSE_FILTER_IGNORE
		b.add_child(t)


func _spawn_bubble() -> void:
	var sim := Game.sim
	var spots: Array = []
	for id in sim.provinces:
		var s: Simulation.ProvinceState = sim.provinces[id]
		for v in s.villages:
			if v.is_clean() or v.is_building():
				spots.append([id, v])
	if spots.is_empty():
		for id in sim.provinces:
			if sim.is_reachable(sim.provinces[id]):
				spots.append([id, null])
	if spots.is_empty():
		return
	var spot: Array = spots[randi() % spots.size()]
	var id: StringName = spot[0]
	var v: Simulation.VillageState = spot[1]
	var roll := randf()
	var kind := "emas" if roll < 0.08 else ("ide" if roll < 0.3 else "lentera")
	var b := TextureButton.new()
	b.texture_normal = BUBBLE_TEX[kind]
	b.ignore_texture_size = true
	b.stretch_mode = TextureButton.STRETCH_KEEP_ASPECT_CENTERED
	b.custom_minimum_size = Vector2(30, 30)
	b.size = Vector2(30, 30)
	b.pivot_offset = Vector2(15, 15)
	var where := v.name() if v else Game.db.get_province(id).display_name
	b.tooltip_text = {"lentera": "Warga %s ingin terlibat! Klik untuk Poin.",
		"ide": "Ide warga %s! Klik: Komunitas wilayah naik.",
		"emas": "Bintang emas di %s! Poin 3x, cepat hilang."}[kind] % where
	var base := (map.village_center(id, v.index) if v else map.node_center(id)) + Vector2(-15, -34)
	b.position = base
	_add_bubble_backing(b)
	bubble_layer.add_child(b)
	# Gelembung pertama dijelaskan lewat notifikasi singkat (dulu langkah tutorial terpisah).
	if not sim.counters.has(&"bubble_hint"):
		sim.counters[&"bubble_hint"] = 1
		toast("Gelembung muncul di peta. Klik untuk Poin tambahan!")
	# Muncul dengan memantul, lalu melayang naik-turun.
	b.scale = Vector2.ZERO
	var pop := b.create_tween()
	pop.tween_property(b, "scale", Vector2.ONE * 1.25, 0.18).set_trans(Tween.TRANS_BACK)
	pop.tween_property(b, "scale", Vector2.ONE, 0.12)
	var bob := b.create_tween().set_loops()
	var amp := 6.0 if kind == "emas" else 3.0
	var period := 0.45 if kind == "emas" else 0.9
	bob.tween_property(b, "position:y", base.y - amp, period).set_trans(Tween.TRANS_SINE)
	bob.tween_property(b, "position:y", base.y, period).set_trans(Tween.TRANS_SINE)
	if kind == "emas":
		var drift := b.create_tween()
		drift.tween_property(b, "position:x", base.x + randf_range(-40, 40), 3.5).set_trans(Tween.TRANS_SINE)
	b.pressed.connect(func():
		_combo = _combo + 1 if _combo_time > 0.0 else 1
		_combo_time = 4.0
		var gain: float = Game.sim.collect_bubble(kind, id, _combo)
		Audio.sfx(&"point")
		var label := "+%.1f P" % gain if kind != "ide" else "+Komunitas  +%.1f P" % gain
		if _combo > 1:
			label += "  combo x%d" % _combo
		_float_text(label, b.position)
		_sparkle(b.position + Vector2(15, 15), kind)
		b.queue_free())
	# Berkedip sebelum hilang.
	var life: float = Game.db.config.bubble_lifetime * (0.6 if kind == "emas" else 1.0)
	var t := b.create_tween()
	t.tween_interval(maxf(0.5, life - 1.5))
	for k in 4:
		t.tween_property(b, "modulate:a", 0.25, 0.18)
		t.tween_property(b, "modulate:a", 1.0, 0.18)
	t.tween_property(b, "modulate:a", 0.0, 0.2)
	t.tween_callback(b.queue_free)


## Percikan piksel kecil saat gelembung diklik.
func _sparkle(center: Vector2, kind: String) -> void:
	var col: Color = {"lentera": Palette.LIT, "ide": Color(0.47, 0.86, 0.78), "emas": Color(1, 0.93, 0.47)}[kind]
	for k in 10:
		var p := ColorRect.new()
		p.color = col
		p.size = Vector2(3, 3)
		p.mouse_filter = Control.MOUSE_FILTER_IGNORE
		p.position = center
		bubble_layer.add_child(p)
		var a := TAU * k / 10.0 + randf() * 0.3
		var t := p.create_tween()
		t.tween_property(p, "position", center + Vector2(cos(a), sin(a)) * randf_range(16, 30), 0.35).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
		t.parallel().tween_property(p, "modulate:a", 0.0, 0.35)
		t.tween_callback(p.queue_free)


func _float_text(text: String, pos: Vector2) -> void:
	var l := Label.new()
	l.text = text
	l.modulate = Palette.LIT
	l.position = pos
	l.add_theme_constant_override("outline_size", 4)
	l.add_theme_color_override("font_outline_color", Color.BLACK)
	bubble_layer.add_child(l)
	var t := l.create_tween()
	t.tween_property(l, "position:y", pos.y - 30, 0.8)
	t.parallel().tween_property(l, "modulate:a", 0.0, 0.8)
	t.tween_callback(l.queue_free)


# ---------------------------------------------------------------- menu & panduan

func _open_menu() -> void:
	modal.show_card("Jeda", null, "", "", ["Lanjut", "Simpan", "Pengaturan", "Panduan", "Menu Utama"], _on_menu_choice)


func _on_menu_choice(i: int) -> void:
	if i == 1:
		_open_overlay(_make_save_panel())
	elif i == 2:
		_open_overlay(SettingsPanel.new())
	elif i == 3:
		_open_guide()
	elif i == 4:
		# Simpan otomatis supaya bisa Lanjutkan dari layar judul.
		Game.save_game(Game.AUTO_SLOT)
		Game.sim = null
		Game.goto("title")


func _make_save_panel() -> LoadPanel:
	var p := LoadPanel.new()
	p.save_mode = true
	return p


## Panel di atas peta (Simpan / Pengaturan). Game tetap dijeda, lalu menu jeda dibuka lagi.
func _open_overlay(panel: Control) -> void:
	Game.hold(&"overlay")
	add_child(panel)
	panel.closed.connect(func():
		Game.release(&"overlay")
		_open_menu())


func _open_guide(index: int = 0) -> void:
	var slides := Game.db.guide_slides
	if slides.is_empty():
		return
	var s: SlideData = slides[index]
	var buttons: Array = []
	if index > 0:
		buttons.append("Kembali")
	buttons.append("Lanjut" if index < slides.size() - 1 else "Tutup")
	modal.show_card("Panduan %d/%d: %s" % [index + 1, slides.size(), s.title], s.image, s.text, "", buttons, _on_guide_choice.bind(index))


func _on_guide_choice(i: int, index: int) -> void:
	var next := index + 1
	if index > 0 and i == 0:
		next = index - 1
	if next < Game.db.guide_slides.size():
		_open_guide(next)
