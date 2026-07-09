package main

// Pomodoro timer — raylib + Odin, Solarized Dark theme, programmable queue.
//
// Build:   odin build . -out:pomodoro
// Run:     ./pomodoro [path/to/queue.txt]   (defaults to "queue.txt")
//
// Install:
//   cp pomodoro ~/bin/
//   cp pomodoro.desktop ~/.local/share/applications/
//   update-desktop-database ~/.local/share/applications/
//
// Config format (see queue.txt for an example):
//   <minutes> <optional label>
//   repeat(N){
//       ...lines, may include nested repeat() blocks...
//   }
//   # a leading '#' makes a line a comment (ignored)
//
// Controls: SPACE pause/resume, N skip to next item, R restart current item,
//           Shift+R reload config, UP/DOWN scroll the "up next" list, ESC quit.

import "core:fmt"
import "core:os"
import rl "vendor:raylib"

// ---------- Solarized Dark palette ----------

BG       := rl.Color{0, 43, 54, 255}
PANEL    := rl.Color{7, 54, 66, 255}
TEXT     := rl.Color{131, 148, 150, 255}
TEXT_DIM := rl.Color{88, 110, 117, 255}
YELLOW   := rl.Color{181, 137, 0, 255}
CYAN     := rl.Color{42, 161, 152, 255}
RED      := rl.Color{220, 50, 47, 255}
GREEN    := rl.Color{133, 153, 0, 255}

// ---------- Data model ----------

Queue_Item :: struct {
	minutes: int,
	label:   string,
}

App_State :: struct {
	queue:     [dynamic]Queue_Item,
	current:   int,
	remaining: f64,
	total:     f64,
	paused:    bool,
	finished:  bool,
	scroll:    int,
	path:      string,
}

// ---------- Small self-contained string helpers ----------
// (kept dependency-free so the config parser doesn't rely on exact
//  core:strings / core:strconv signatures)

trim_space_simple :: proc(s: string) -> string {
	start := 0
	end := len(s)
	for start < end && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r') {
		start += 1
	}
	for end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r') {
		end -= 1
	}
	return s[start:end]
}

has_prefix :: proc(s: string, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	return s[:len(prefix)] == prefix
}

parse_int_simple :: proc(s: string) -> int {
	value := 0
	negative := false
	start := 0
	if len(s) > 0 && s[0] == '-' {
		negative = true
		start = 1
	}
	for i in start ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			break
		}
		value = value * 10 + int(c - '0')
	}
	if negative {
		value = -value
	}
	return value
}

to_lower_byte :: proc(c: byte) -> byte {
	if c >= 'A' && c <= 'Z' {
		return c + 32
	}
	return c
}

contains_ci :: proc(s: string, sub: string) -> bool {
	if len(sub) == 0 {
		return true
	}
	if len(sub) > len(s) {
		return false
	}
	for i in 0 ..= len(s) - len(sub) {
		matched := true
		for j in 0 ..< len(sub) {
			if to_lower_byte(s[i + j]) != to_lower_byte(sub[j]) {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

split_into_lines :: proc(s: string) -> [dynamic]string {
	lines := make([dynamic]string)
	start := 0
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			line := s[start:i]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			append(&lines, line)
			start = i + 1
		}
	}
	if start < len(s) {
		append(&lines, s[start:])
	}
	return lines
}

// ---------- Config parsing ----------

parse_item_line :: proc(line: string) -> Queue_Item {
	space_idx := -1
	for i in 0 ..< len(line) {
		if line[i] == ' ' {
			space_idx = i
			break
		}
	}
	minutes_str := line
	label := ""
	if space_idx != -1 {
		minutes_str = line[:space_idx]
		label = trim_space_simple(line[space_idx + 1:])
	}
	return Queue_Item{parse_int_simple(minutes_str), label}
}

// Recursive-descent parse of lines starting at idx^. Stops at a line
// containing only "}" (consuming it) or at end of input. Handles
// nested repeat(N){ ... } blocks.
parse_lines :: proc(lines: []string, idx: ^int) -> [dynamic]Queue_Item {
	items := make([dynamic]Queue_Item)

	for idx^ < len(lines) {
		raw := lines[idx^]
		line := trim_space_simple(raw)

		if line == "" {
			idx^ += 1
			continue
		}

		if has_prefix(line, "#") {
			idx^ += 1
			continue
		}

		if line == "}" {
			idx^ += 1
			return items
		}

		if has_prefix(line, "repeat(") {
			close_idx := -1
			for i in 7 ..< len(line) {
				if line[i] == ')' {
					close_idx = i
					break
				}
			}
			n := 1
			if close_idx != -1 {
				n = parse_int_simple(line[7:close_idx])
			}
			idx^ += 1 // consume the "repeat(N){" line
			inner := parse_lines(lines, idx)
			for _ in 0 ..< n {
				for it in inner {
					append(&items, it)
				}
			}
			continue
		}

		append(&items, parse_item_line(line))
		idx^ += 1
	}

	return items
}

// ---------- Timer logic ----------

advance :: proc(state: ^App_State) {
	if state.current + 1 < len(state.queue) {
		state.current += 1
		state.total = f64(state.queue[state.current].minutes * 60)
		state.remaining = state.total
	} else {
		state.finished = true
		state.remaining = 0
	}
}

update :: proc(state: ^App_State) {
	if rl.IsKeyPressed(.SPACE) {
		state.paused = !state.paused
	}
	if rl.IsKeyPressed(.N) {
		advance(state)
	}
	if rl.IsKeyPressed(.R) {
		shift_held := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
		if shift_held {
			load_config(state)
		} else {
			state.remaining = state.total
			state.paused = false
		}
	}
	if rl.IsKeyPressed(.DOWN) {
		state.scroll += 1
	}
	if rl.IsKeyPressed(.UP) && state.scroll > 0 {
		state.scroll -= 1
	}

	if state.finished || state.paused {
		return
	}

	state.remaining -= f64(rl.GetFrameTime())
	if state.remaining <= 0 {
		advance(state)
	}
}

// ---------- Drawing ----------

draw :: proc(state: ^App_State) {
	defer free_all(context.temp_allocator)

	rl.BeginDrawing()
	defer rl.EndDrawing()
	rl.ClearBackground(BG)

	w := rl.GetScreenWidth()
	h := rl.GetScreenHeight()

	item := state.queue[state.current]
	accent := YELLOW
	if contains_ci(item.label, "break") || contains_ci(item.label, "rest") {
		accent = CYAN
	}
	if state.finished {
		accent = GREEN
	}

	label_text := item.label
	if len(label_text) == 0 {
		label_text = "Pomodoro"
	}
	if state.finished {
		label_text = "Queue complete"
	}
	label_c := fmt.ctprintf("%s", label_text)
	label_size := i32(48)
	label_w := rl.MeasureText(label_c, label_size)
	rl.DrawText(label_c, w / 2 - label_w / 2, 60, label_size, accent)

	remaining_i := int(state.remaining)
	if remaining_i < 0 {
		remaining_i = 0
	}
	mins := remaining_i / 60
	secs := remaining_i % 60
	time_c := fmt.ctprintf("%02d:%02d", mins, secs)
	time_size := i32(144)
	time_w := rl.MeasureText(time_c, time_size)
	rl.DrawText(time_c, w / 2 - time_w / 2, 130, time_size, TEXT)

	bar_w := i32(500)
	bar_h := i32(14)
	bar_x := w / 2 - bar_w / 2
	bar_y := i32(300)
	rl.DrawRectangle(bar_x, bar_y, bar_w, bar_h, PANEL)

	progress := f32(0)
	if state.total > 0 {
		progress = f32(1.0 - state.remaining / state.total)
	}
	if progress < 0 {
		progress = 0
	}
	if progress > 1 {
		progress = 1
	}
	rl.DrawRectangle(bar_x, bar_y, i32(f32(bar_w) * progress), bar_h, accent)

	if state.paused && !state.finished {
		paused_c: cstring = "PAUSED"
		p_w := rl.MeasureText(paused_c, 20)
		rl.DrawText(paused_c, w / 2 - p_w / 2, 335, 20, RED)
	}

	list_title: cstring = "UP NEXT"
	rl.DrawText(list_title, 40, 370, 18, TEXT_DIM)

	y := i32(400)
	row_h := i32(26)
	hint_area := i32(50) // reserve space at bottom for the hint bar
	available := h - hint_area - y
	visible_rows := int(available / row_h)
	if visible_rows < 1 {
		visible_rows = 1
	}
	upcoming_start := state.current + 1 + state.scroll
	drawn := 0
	for i := upcoming_start; i < len(state.queue) && drawn < visible_rows; i += 1 {
		it := state.queue[i]
		lbl := it.label
		if len(lbl) == 0 {
			lbl = "Pomodoro"
		}
		row_accent := TEXT
		if contains_ci(it.label, "break") || contains_ci(it.label, "rest") {
			row_accent = TEXT_DIM
		}
		row_c := fmt.ctprintf("%d min  -  %s", it.minutes, lbl)
		rl.DrawText(row_c, 40, y, 18, row_accent)
		y += row_h
		drawn += 1
	}
	if upcoming_start >= len(state.queue) {
		none_c: cstring = "(none - this is the last item in the queue)"
		rl.DrawText(none_c, 40, y, 18, TEXT_DIM)
	}

	hint: cstring = "SPACE pause/resume   N skip   R restart   Shift+R reload   UP/DOWN scroll   ESC quit"
	hint_w := rl.MeasureText(hint, 16)
	rl.DrawText(hint, w / 2 - hint_w / 2, h - 40, 16, TEXT_DIM)
}

// ---------- Config loading ----------

load_config :: proc(state: ^App_State) {
	data, err := os.read_entire_file(state.path, context.allocator)
	if err != nil {
		fmt.println("Could not read config file:", state.path)
		return
	}

	text := string(data)
	lines := split_into_lines(text)
	idx := 0
	queue := parse_lines(lines[:], &idx)

	if len(queue) == 0 {
		fmt.println("Config produced an empty queue:", state.path)
		return
	}

	state.queue = queue
	state.current = 0
	state.total = f64(queue[0].minutes * 60)
	state.remaining = state.total
	state.paused = false
	state.finished = false
	state.scroll = 0
}

// ---------- Entry point ----------

main :: proc() {
	path := "queue.txt"
	if len(os.args) > 1 {
		path = os.args[1]
	}

	state: App_State
	state.path = path
	load_config(&state)

	if len(state.queue) == 0 {
		return
	}

	rl.SetConfigFlags({.WINDOW_RESIZABLE})
	rl.InitWindow(900, 520, "Pomodoro")
	rl.SetTargetFPS(60)

	for !rl.WindowShouldClose() {
		update(&state)
		draw(&state)
	}

	rl.CloseWindow()
}
