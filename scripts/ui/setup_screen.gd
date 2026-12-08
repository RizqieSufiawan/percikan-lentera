extends Control
## Layar persiapan: pilih wilayah awal langsung di peta, kloter pertama, energi tim KKN,
## dan nama komunitas. Hanya energi dengan kkn_available = true yang bisa dipilih.
## Kecocokan tidak ditampilkan: pemain menebak dari ciri alam wilayah.
##
## Fokus layar ini memakai SOROTAN, bukan kotak petunjuk: langkah yang sedang diminta tampil
## paling terang, sisanya diredupkan (lihat _apply_spotlight). Urutan langkah:
## peta -> kloter -> energi -> nama tim -> "Mulai KKN". Langkah selesai tetap bisa diklik dan
## perubahannya langsung memperbarui langkah sesudahnya.

enum Step { MAP, VILLAGE, ENERGY, NAME, START }

const OPACITY_ACTIVE := 1.0
## Langkah yang sudah selesai: masih bisa dibaca dan diklik untuk diubah.
const OPACITY_COMPLETED := 0.7
## Langkah yang belum giliran (dan semua hiasan layar): samar, tidak bisa diklik.
const OPACITY_DIM := 0.35
const FADE_DURATION := 0.2
const ENERGY_HINT := "Pilih energi di atas, sesuaikan dengan ciri desa."
## Garis pemisah kolom: garisnya sendiri sudah setengah transparan di scene.
const SEP_ALPHA := 0.5
## Daftar "belum diisi" di bawah tombol Mulai: tetap paling terang di antara yang diredupkan.
const MISSING_HINT_OPACITY := 0.85

var _energy_buttons: Dictionary = {}
var _active_step: Step = Step.MAP
var _editing_name: bool = false
var _just_changed_province: bool = false
var _focus_tween: Tween
var _name_idle_timer: Timer

@onready var map: MapView = %MapView


func _ready() -> void:
	# Pas ke bagian daratan saja (tanpa laut kosong di atas dan bawah) supaya peta lebih besar.
	map.view_rect = Rect2(10, 128, 1260, 484)
	map.build()
	map.set_preview()
	map.province_clicked.connect(_pick_province)
	# Klik kloter di peta juga memilihnya (kecuali saat baru saja berpindah wilayah).
	map.village_clicked.connect(func(pid: StringName, idx: int):
		if _just_changed_province:
			return
		if pid == Game.chosen_province:
			Audio.sfx(&"click")
			_select_village_item(idx))
	var egroup := ButtonGroup.new()
	for e in Game.db.energies:
		if not e.kkn_available:
			continue
		var b := Button.new()
		b.icon = e.icon
		b.text = e.display_name
		b.toggle_mode = true
		b.button_group = egroup
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.custom_minimum_size = Vector2(0, 40)
		b.tooltip_text = e.display_name
		b.pressed.connect(_pick_energy.bind(e.id))
		%EnergyList.add_child(b)
		_energy_buttons[e.id] = b
	%VillagePick.item_selected.connect(_pick_village)
	# Daftar kloter panjang: popup dibatasi ±6 baris lalu bisa di-scroll.
	%VillagePick.get_popup().max_size = Vector2i(100000, 200)
	_name_idle_timer = Timer.new()
	_name_idle_timer.one_shot = true
	_name_idle_timer.wait_time = 0.6
	_name_idle_timer.timeout.connect(_finish_name_editing)
	add_child(_name_idle_timer)
	%NameEdit.text = Game.chosen_name
	%NameEdit.placeholder_text = "Ketik nama timmu (wajib)"
	%NameEdit.text_changed.connect(_on_name_changed)
	%NameEdit.text_submitted.connect(_on_name_submitted)
	%NameEdit.focus_entered.connect(_on_name_focus_entered)
	%NameEdit.focus_exited.connect(_on_name_focus_exited)
	%StartBtn.pressed.connect(_on_start)
	%StartBtn.mouse_entered.connect(_on_start_hovered)
	%BackBtn.pressed.connect(func(): Game.goto("title"))
	if Game.chosen_province != &"" and Game.db.get_province(Game.chosen_province) != null:
		var keep_village := Game.chosen_village
		var keep_energy := Game.chosen_energy
		_pick_province(Game.chosen_province, false, false)
		if keep_village >= 0:
			_select_village_item(keep_village, false)
		if _energy_buttons.has(keep_energy):
			_energy_buttons[keep_energy].set_pressed_no_signal(true)
			_pick_energy(keep_energy, false, false)
		else:
			Game.chosen_energy = &""
			_reset_energy_ui()
	else:
		Game.chosen_province = &""
		Game.chosen_village = -1
		Game.chosen_energy = &""
		map.set_selected(&"")
		map.set_selected_village(&"", -1)
		_reset_energy_ui()
	_refresh_state(false)


func _clear_just_changed() -> void:
	_just_changed_province = false


func _stop_name_editing() -> void:
	_name_idle_timer.stop()
	_editing_name = false
	if %NameEdit.has_focus():
		%NameEdit.release_focus()


## Memilih wilayah (langkah 1). Wilayah lain = mulai ulang dari langkah kloter: kloter dan energi
## yang dipilih tadi milik wilayah yang lama.
func _pick_province(id: StringName, sound: bool = true, animate: bool = true) -> void:
	if sound:
		Audio.sfx(&"click")
	_stop_name_editing()
	var was_province := Game.chosen_province
	if was_province == id and %Columns.visible:
		return
	if was_province != id:
		_just_changed_province = true
		call_deferred("_clear_just_changed")
		Game.chosen_village = -1
		Game.chosen_energy = &""
		_reset_energy_ui()
	Game.chosen_province = id
	map.set_selected(id)
	var p := Game.db.get_province(id)
	var n := 0
	var fossil := 0
	for v in p.village_list:
		n += v.size
		if v.start_fossil:
			fossil += v.size
	_fill_villages(p)
	%RegionName.text = "1. %s" % p.display_name
	var members := p.members_text()
	%RegionTotal.text = "%s%s · %s desa · %d kloter" % [
		p.island.display_name,
		(" (" + members + ")") if members != "" else "",
		Simulation.ribu(n), p.village_list.size()]
	var dark := maxi(0, n - fossil)
	%FossilBar.visible = fossil > 0
	%FossilBar.size_flags_stretch_ratio = maxf(1.0, float(fossil))
	%DarkBar.visible = dark > 0
	%DarkBar.size_flags_stretch_ratio = maxf(1.0, float(dark))
	%FossilCount.text = "%s fosil" % Simulation.ribu(fossil)
	%DarkCount.text = "%s tanpa listrik" % Simulation.ribu(dark)
	%ProvinceNote.text = p.note
	%ProvinceNote.visible = p.note != ""
	_fill_traits(p)
	var showing_first_time: bool = not %Columns.visible
	%PickRegionHint.visible = false
	%Columns.visible = true
	if showing_first_time and animate:
		%Columns.modulate.a = 0.0
		var tw := create_tween().set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
		tw.tween_property(%Columns, "modulate:a", 1.0, FADE_DURATION)
	else:
		%Columns.modulate.a = 1.0
	_refresh_state(animate)


## Ciri desa wilayah ini sebagai daftar ikon + jumlah desa, terurut dari yang paling banyak.
func _fill_traits(p: ProvinceData) -> void:
	for c in %TraitGrid.get_children():
		c.queue_free()
	var counts: Dictionary = {}
	for v in p.village_list:
		for t in v.traits:
			counts[t] = counts.get(t, 0) + v.size
	var keys := counts.keys()
	keys.sort_custom(func(a, b): return counts[a] > counts[b])
	for k in keys:
		var td := Game.db.get_trait(k)
		var row := HBoxContainer.new()
		row.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_theme_constant_override("separation", 5)
		if td and td.description != "":
			row.tooltip_text = "%s (%s desa)\n%s" % [td.display_name, Simulation.ribu(counts[k]), td.description]
		if td and td.icon:
			var icon_rect := TextureRect.new()
			icon_rect.texture = td.icon
			icon_rect.custom_minimum_size = Vector2(18, 18)
			icon_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			icon_rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
			icon_rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
			icon_rect.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			icon_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
			row.add_child(icon_rect)
		var lbl := Label.new()
		lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		lbl.text = "%s %s" % [Simulation.ribu(counts[k]), td.display_name if td else String(k)]
		row.add_child(lbl)
		%TraitGrid.add_child(row)


## Daftar kloter wilayah ini. Tidak ada pilihan otomatis: pemain harus membaca ciri desa dan memilih.
func _fill_villages(p: ProvinceData) -> void:
	var pick: OptionButton = %VillagePick
	pick.clear()
	for i in p.village_list.size():
		var v: VillageData = p.village_list[i]
		var traits: Array[String] = []
		for t in v.traits:
			var td := Game.db.get_trait(t)
			traits.append(td.display_name if td else String(t))
		var text := "%s · %s · %s desa%s" % [v.display_name, ", ".join(traits), Simulation.ribu(v.size),
			"" if v.start_fossil else " (gelap)"]
		pick.add_item(text, i)
		pick.set_item_metadata(pick.item_count - 1, i)
	pick.select(-1)
	pick.text = "Pilih kloter (daftar atau klik di peta)"
	pick.tooltip_text = ""
	Game.chosen_village = -1
	map.set_selected_village(p.id, -1)


func _select_village_item(index: int, animate: bool = true) -> void:
	_stop_name_editing()
	var pick: OptionButton = %VillagePick
	for i in pick.item_count:
		if pick.get_item_metadata(i) == index:
			pick.select(i)
			Game.chosen_village = index
			map.set_selected_village(Game.chosen_province, index)
			pick.tooltip_text = pick.get_item_text(i)
			_refresh_state(animate)
			return


func _pick_village(item: int) -> void:
	Audio.sfx(&"click")
	_stop_name_editing()
	Game.chosen_village = %VillagePick.get_item_metadata(item)
	map.set_selected_village(Game.chosen_province, Game.chosen_village)
	%VillagePick.tooltip_text = %VillagePick.get_item_text(item)
	_refresh_state(true)


func _reset_energy_ui() -> void:
	for b in _energy_buttons.values():
		b.set_pressed_no_signal(false)
	%EnergyHint.text = ENERGY_HINT
	%EnergyHint.visible = true
	%EnergyPro.visible = false
	%EnergyCon.visible = false


## Keterangan energi dipecah jadi untung (+) dan rugi (-) supaya mudah dibandingkan.
func _set_energy_pro_con(e: EnergyData) -> void:
	var desc: String = e.description.strip_edges()
	var dot: int = desc.find(". ")
	var body: String = desc.substr(dot + 2) if dot >= 0 else desc
	if body.ends_with("."):
		body = body.left(body.length() - 1)
	var parts: PackedStringArray = body.split(", tapi ", false, 1)
	%EnergyHint.visible = false
	if parts.size() == 2:
		var pro_text: String = parts[0].strip_edges()
		var con_text: String = parts[1].strip_edges()
		if con_text.length() > 0:
			con_text = con_text[0].to_upper() + con_text.substr(1)
		%EnergyPro.text = "+ " + pro_text
		%EnergyPro.visible = true
		%EnergyCon.text = "- " + con_text
		%EnergyCon.visible = true
	else:
		%EnergyPro.text = desc
		%EnergyPro.visible = true
		%EnergyCon.visible = false


func _pick_energy(id: StringName, sound: bool = true, animate: bool = true) -> void:
	if sound:
		Audio.sfx(&"click")
	_stop_name_editing()
	var had_energy := Game.chosen_energy != &""
	Game.chosen_energy = id
	var e := Game.db.get_energy(id)
	_set_energy_pro_con(e)
	var should_focus_name: bool = not had_energy and %NameEdit.text.strip_edges() == "" and animate
	_refresh_state(animate)
	if should_focus_name:
		%NameEdit.grab_focus()


func _on_name_changed(_t: String) -> void:
	_editing_name = %NameEdit.has_focus()
	if %NameEdit.text.strip_edges() != "":
		_name_idle_timer.start()
	else:
		_name_idle_timer.stop()
	_refresh_state(true)


func _on_name_submitted(_t: String) -> void:
	if %NameEdit.text.strip_edges() != "":
		_stop_name_editing()
		_refresh_state(true)
		if not %StartBtn.disabled:
			%StartBtn.grab_focus()


func _on_name_focus_entered() -> void:
	_editing_name = true
	_refresh_state(true)


func _on_name_focus_exited() -> void:
	_stop_name_editing()
	_refresh_state(true)


func _on_start_hovered() -> void:
	if _active_step == Step.NAME and not %StartBtn.disabled:
		_stop_name_editing()
		_refresh_state(true)


func _finish_name_editing() -> void:
	if %NameEdit.text.strip_edges() != "":
		_editing_name = false
		_refresh_state(true)


## Langkah yang sedang diminta: satu langkah saja, berurutan dari peta sampai tombol Mulai.
func _compute_step(has_region: bool, has_village: bool, has_energy: bool, has_name: bool) -> Step:
	if not has_region:
		return Step.MAP
	if not has_village:
		return Step.VILLAGE
	if not has_energy:
		return Step.ENERGY
	if not has_name or _editing_name:
		return Step.NAME
	return Step.START


func _refresh_state(animate: bool = true) -> void:
	var has_region := Game.chosen_province != &"" and Game.db.get_province(Game.chosen_province) != null
	var has_village := has_region and Game.chosen_village >= 0
	var has_energy := has_village and Game.chosen_energy != &"" and _energy_buttons.has(Game.chosen_energy)
	var has_name: bool = has_energy and %NameEdit.text.strip_edges() != ""

	_active_step = _compute_step(has_region, has_village, has_energy, has_name)

	# Tombol Mulai & daftar kekurangan di bawahnya.
	var missing: Array[String] = []
	if not has_region:
		missing.append("wilayah")
	if not has_village:
		missing.append("kloter")
	if not has_energy:
		missing.append("energi")
	if not has_name:
		missing.append("nama tim")
	var can_start := missing.is_empty()
	%StartBtn.disabled = not can_start
	%StartBtn.focus_mode = Control.FOCUS_ALL if can_start else Control.FOCUS_NONE
	if can_start:
		%MissingHint.text = ""
		%StartBtn.tooltip_text = ""
	else:
		var msg := "Belum diisi: " + ", ".join(missing)
		%MissingHint.text = msg
		%StartBtn.tooltip_text = msg

	# Langkah yang belum giliran tidak bisa diklik / difokus; langkah selesai tetap bisa diubah.
	%VillagePick.disabled = not has_region
	%VillagePick.focus_mode = Control.FOCUS_ALL if has_region else Control.FOCUS_NONE

	var energy_enabled := _active_step >= Step.ENERGY
	for b in _energy_buttons.values():
		b.disabled = not energy_enabled
		b.mouse_filter = Control.MOUSE_FILTER_STOP if energy_enabled else Control.MOUSE_FILTER_IGNORE
		b.focus_mode = Control.FOCUS_ALL if energy_enabled else Control.FOCUS_NONE

	var name_enabled := _active_step >= Step.NAME
	%NameEdit.editable = name_enabled
	%NameEdit.mouse_filter = Control.MOUSE_FILTER_STOP if name_enabled else Control.MOUSE_FILTER_IGNORE
	%NameEdit.focus_mode = Control.FOCUS_ALL if name_enabled else Control.FOCUS_NONE

	_apply_spotlight(has_region, can_start, animate)


func _step_opacity(step: Step) -> float:
	if _active_step == step:
		return OPACITY_ACTIVE
	if _active_step > step:
		return OPACITY_COMPLETED
	return OPACITY_DIM


## Sorotan langkah aktif (tanpa kotak/garis): langkah aktif 100%, langkah selesai ±70% (masih bisa
## diklik untuk diubah), langkah berikutnya dan hiasan layar ±35%. "Kembali" ikut redup tapi selalu
## bisa diklik. Perpindahan fokus memakai fade singkat FADE_DURATION.
func _apply_spotlight(has_region: bool, can_start: bool, animate: bool) -> void:
	var targets: Dictionary = {
		# Hiasan layar: tidak pernah jadi langkah, jadi selalu redup.
		%Title: OPACITY_DIM,
		%BackBtn: OPACITY_DIM,
		# Peta = langkah 1, begitupula legenda dan ringkasan wilayah yang dipilih.
		map: _step_opacity(Step.MAP),
		%Legend: _step_opacity(Step.MAP),
	}
	if has_region:
		targets[%RegionHeader] = _step_opacity(Step.MAP)
		targets[%RegionStats] = _step_opacity(Step.MAP)
		targets[%VillageRow] = _step_opacity(Step.VILLAGE)
		targets[%VSep1] = SEP_ALPHA * _step_opacity(Step.VILLAGE)
		targets[%EnergyCol] = _step_opacity(Step.ENERGY)
		targets[%VSep2] = SEP_ALPHA * _step_opacity(Step.ENERGY)
		targets[%NameBox] = _step_opacity(Step.NAME)
		targets[%StartBtn] = _step_opacity(Step.START)
		targets[%MissingHint] = 0.0 if can_start else MISSING_HINT_OPACITY
	else:
		# Belum ada wilayah: hanya petunjuk di panel bawah yang ditampilkan.
		targets[%PickRegionHint] = OPACITY_ACTIVE

	if _focus_tween and _focus_tween.is_valid():
		_focus_tween.kill()

	if not animate:
		for node in targets:
			node.modulate.a = targets[node]
		return

	_focus_tween = create_tween().set_parallel(true).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	for node in targets:
		_focus_tween.tween_property(node, "modulate:a", targets[node], FADE_DURATION)


func _on_start() -> void:
	if %StartBtn.disabled:
		return
	Audio.sfx(&"click")
	Game.chosen_name = %NameEdit.text.strip_edges()
	Game.new_game()
	Game.goto("game")
