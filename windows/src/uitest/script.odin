package uitest

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

import "veil:input"

Size_Step :: struct {
	width, height: f32,
}

Scale_Step :: struct {
	scale: f32,
}

Theme_Step :: struct {
	dark: bool,
}

Wait_Step :: struct {}

Tick_Step :: struct {
	duration: time.Duration,
}

Click_Step :: struct {
	target: Selector,
	button: input.Mouse_Button,
	count:  u8,
}

Hover_Step :: struct {
	target: Selector,
}

Leave_Step :: struct {}

Press_Step :: struct {
	target: Selector,
}

Release_Step :: struct {}

Drag_Goal :: union {
	Selector,
	[2]f32,
}

Drag_Step :: struct {
	from: Selector,
	goal: Drag_Goal,
}

Wheel_Step :: struct {
	target: Selector,
	delta:  [2]f32,
}

Type_Step :: struct {
	text: string,
}

Key_Step :: struct {
	combo: input.Key_Combo,
}

Compose_Step :: struct {
	text:   string,
	cursor: int,
}

Commit_Step :: struct {
	text: string,
}

Cancel_Step :: struct {}

Focus_Step :: struct {
	focused: bool,
}

Expect_Step :: struct {
	target: Selector,
	count:  Maybe(int),
}

Shot_Step :: struct {
	name: string,
}

Tree_Step :: struct {
	name: string,
}

Host_Step :: struct {
	name: string,
	args: []string,
}

Action :: union {
	Size_Step,
	Scale_Step,
	Theme_Step,
	Wait_Step,
	Tick_Step,
	Click_Step,
	Hover_Step,
	Leave_Step,
	Press_Step,
	Release_Step,
	Drag_Step,
	Wheel_Step,
	Type_Step,
	Key_Step,
	Compose_Step,
	Commit_Step,
	Cancel_Step,
	Focus_Step,
	Expect_Step,
	Shot_Step,
	Tree_Step,
	Host_Step,
}

Step :: struct {
	line:   int,
	action: Action,
}

Problem :: Maybe(string)

Failure :: struct {
	line:    int,
	message: string,
}

ANY_COUNT :: -1

Command_Spec :: struct {
	name:     string,
	usage:    string,
	min_args: int,
	max_args: int,
}

Verb :: enum u8 {
	Size,
	Scale,
	Theme,
	Wait,
	Tick,
	Click,
	Double_Click,
	Right_Click,
	Hover,
	Leave,
	Press,
	Release,
	Drag,
	Wheel,
	Type,
	Key,
	Compose,
	Commit,
	Cancel,
	Focus,
	Expect,
	Shot,
	Tree,
}

@(rodata)
VERBS := [Verb]Command_Spec {
	.Size         = {"size", "size WIDTH HEIGHT", 2, 2},
	.Scale        = {"scale", "scale FACTOR", 1, 1},
	.Theme        = {"theme", "theme dark|light", 1, 1},
	.Wait         = {"wait", "wait", 0, 0},
	.Tick         = {"tick", "tick MILLISECONDS", 1, 1},
	.Click        = {"click", "click SELECTOR", 1, ANY_COUNT},
	.Double_Click = {"double-click", "double-click SELECTOR", 1, ANY_COUNT},
	.Right_Click  = {"right-click", "right-click SELECTOR", 1, ANY_COUNT},
	.Hover        = {"hover", "hover SELECTOR", 1, ANY_COUNT},
	.Leave        = {"leave", "leave", 0, 0},
	.Press        = {"press", "press SELECTOR", 1, ANY_COUNT},
	.Release      = {"release", "release", 0, 0},
	.Drag         = {"drag", "drag SELECTOR to SELECTOR, or drag SELECTOR by DX DY", 3, ANY_COUNT},
	.Wheel        = {"wheel", "wheel SELECTOR DX DY", 3, ANY_COUNT},
	.Type         = {"type", "type TEXT", 1, ANY_COUNT},
	.Key          = {"key", "key COMBO, such as key Ctrl+C", 1, 1},
	.Compose      = {"compose", "compose TEXT [CURSOR]", 1, 2},
	.Commit       = {"commit", "commit TEXT", 1, 1},
	.Cancel       = {"cancel", "cancel", 0, 0},
	.Focus        = {"focus", "focus on|off", 1, 1},
	.Expect       = {"expect", "expect SELECTOR [count:N]", 1, ANY_COUNT},
	.Shot         = {"shot", "shot NAME", 1, 1},
	.Tree         = {"tree", "tree NAME", 1, 1},
}

parse :: proc(
	source: string,
	commands: []Command_Spec = nil,
	allocator := context.allocator,
) -> (
	steps: []Step,
	failures: []Failure,
) {
	found := make([dynamic]Step, allocator)
	problems := make([dynamic]Failure, allocator)
	rest := strings.trim_prefix(source, "\ufeff")
	line := 0
	for text in strings.split_lines_iterator(&rest) {
		line += 1
		if strings.trim_space(text) == "" do continue
		action, problem := parse_line(text, commands, allocator)
		if problem == nil do problem = output_name_problem(found[:], action, allocator)
		if problem != nil {
			append(&problems, Failure{line = line, message = problem.? or_else ""})
			continue
		}
		append(&found, Step{line = line, action = action})
	}
	return found[:], problems[:]
}

parse_line :: proc(
	text: string,
	commands: []Command_Spec = nil,
	allocator := context.allocator,
) -> (
	action: Action,
	problem: Problem,
) {
	rest := strings.trim_space(text)
	word := rest
	if cut := strings.index_any(rest, " \t"); cut >= 0 {
		word, rest = rest[:cut], strings.trim_left_space(rest[cut:])
	} else {
		rest = ""
	}
	for spec, verb in VERBS {
		if spec.name != word do continue
		if verb == .Type do return parse_type(rest, allocator)
		tokens := scan_arguments(spec, rest, text, allocator) or_return
		return parse_verb(verb, tokens, text, allocator)
	}
	for spec in commands {
		if spec.name != word do continue
		tokens := scan_arguments(spec, rest, text, allocator) or_return
		args := make([]string, len(tokens), allocator)
		for token, i in tokens do args[i] = token_text(token, allocator)
		return Host_Step{name = strings.clone(word, allocator), args = args}, nil
	}
	return nil, fmt.aprintf("expected a command (%s), got %q", command_names(commands), word, allocator = allocator)
}

format :: proc(steps: []Step, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for step in steps {
		write_action(&b, step.action)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

write_action :: proc(b: ^strings.Builder, action: Action) {
	switch a in action {
	case Size_Step:
		fmt.sbprintf(b, "size %v %v", a.width, a.height)
	case Scale_Step:
		fmt.sbprintf(b, "scale %v", a.scale)
	case Theme_Step:
		fmt.sbprintf(b, "theme %s", "dark" if a.dark else "light")
	case Wait_Step:
		strings.write_string(b, "wait")
	case Tick_Step:
		fmt.sbprintf(b, "tick %d", i64(a.duration / time.Millisecond))
	case Click_Step:
		verb := Verb.Click
		if a.button == .Right {
			verb = .Right_Click
		} else if a.count == 2 {
			verb = .Double_Click
		}
		fmt.sbprintf(b, "%s ", VERBS[verb].name)
		write_selector(b, a.target)
	case Hover_Step:
		strings.write_string(b, "hover ")
		write_selector(b, a.target)
	case Leave_Step:
		strings.write_string(b, "leave")
	case Press_Step:
		strings.write_string(b, "press ")
		write_selector(b, a.target)
	case Release_Step:
		strings.write_string(b, "release")
	case Drag_Step:
		strings.write_string(b, "drag ")
		write_selector(b, a.from)
		switch goal in a.goal {
		case Selector:
			strings.write_string(b, " to ")
			write_selector(b, goal)
		case [2]f32:
			fmt.sbprintf(b, " by %v %v", goal.x, goal.y)
		}
	case Wheel_Step:
		strings.write_string(b, "wheel ")
		write_selector(b, a.target)
		fmt.sbprintf(b, " %v %v", a.delta.x, a.delta.y)
	case Type_Step:
		strings.write_string(b, "type ")
		if typed_plainly(a.text) {
			strings.write_string(b, a.text)
		} else {
			write_quoted(b, a.text)
		}
	case Key_Step:
		strings.write_string(b, "key ")
		write_combo(b, a.combo)
	case Compose_Step:
		strings.write_string(b, "compose ")
		write_token(b, a.text)
		if a.cursor != len(a.text) do fmt.sbprintf(b, " %d", a.cursor)
	case Commit_Step:
		strings.write_string(b, "commit ")
		write_token(b, a.text)
	case Cancel_Step:
		strings.write_string(b, "cancel")
	case Focus_Step:
		fmt.sbprintf(b, "focus %s", "on" if a.focused else "off")
	case Expect_Step:
		strings.write_string(b, "expect ")
		write_selector(b, a.target)
		if count, has := a.count.?; has do fmt.sbprintf(b, " count:%d", count)
	case Shot_Step:
		fmt.sbprintf(b, "shot %s", a.name)
	case Tree_Step:
		fmt.sbprintf(b, "tree %s", a.name)
	case Host_Step:
		strings.write_string(b, a.name)
		for arg in a.args {
			strings.write_byte(b, ' ')
			write_token(b, arg)
		}
	}
}

@(private = "file")
parse_verb :: proc(
	verb: Verb,
	tokens: []Token,
	line: string,
	allocator := context.allocator,
) -> (
	action: Action,
	problem: Problem,
) {
	switch verb {
	case .Size:
		width := parse_positive(tokens[0], "a width", allocator) or_return
		height := parse_positive(tokens[1], "a height", allocator) or_return
		return Size_Step{width, height}, nil
	case .Scale:
		scale := parse_positive(tokens[0], "a scale", allocator) or_return
		return Scale_Step{scale}, nil
	case .Theme:
		dark := parse_choice(tokens[0], "dark", "light", allocator) or_return
		return Theme_Step{dark}, nil
	case .Wait:
		return Wait_Step{}, nil
	case .Tick:
		ms := parse_whole(tokens[0], "a number of milliseconds", allocator) or_return
		return Tick_Step{time.Duration(ms) * time.Millisecond}, nil
	case .Click:
		target := parse_target(tokens, allocator) or_return
		return Click_Step{target, .Left, 1}, nil
	case .Double_Click:
		target := parse_target(tokens, allocator) or_return
		return Click_Step{target, .Left, 2}, nil
	case .Right_Click:
		target := parse_target(tokens, allocator) or_return
		return Click_Step{target, .Right, 1}, nil
	case .Hover:
		target := parse_target(tokens, allocator) or_return
		return Hover_Step{target}, nil
	case .Leave:
		return Leave_Step{}, nil
	case .Press:
		target := parse_target(tokens, allocator) or_return
		return Press_Step{target}, nil
	case .Release:
		return Release_Step{}, nil
	case .Drag:
		return parse_drag(tokens, line, allocator)
	case .Wheel:
		cut := len(tokens) - 2
		target := parse_target(tokens[:cut], allocator) or_return
		dx := parse_number(tokens[cut], "a horizontal wheel delta", allocator) or_return
		dy := parse_number(tokens[cut + 1], "a vertical wheel delta", allocator) or_return
		return Wheel_Step{target, {dx, dy}}, nil
	case .Type:
		return Type_Step{token_text(tokens[0], allocator)}, nil
	case .Key:
		text := token_text(tokens[0], allocator)
		combo, ok := parse_combo(text)
		if !ok {
			return nil, fmt.aprintf("expected a key such as Down, F5 or Ctrl+C, got %q", text, allocator = allocator)
		}
		return Key_Step{combo}, nil
	case .Compose:
		text := token_text(tokens[0], allocator)
		cursor := len(text)
		if len(tokens) == 2 do cursor = parse_whole(tokens[1], "a cursor byte offset", allocator) or_return
		if !on_rune_boundary(text, cursor) {
			return nil, fmt.aprintf(
				"expected a cursor on a character boundary in 0..%d, got %d",
				len(text),
				cursor,
				allocator = allocator,
			)
		}
		return Compose_Step{text, cursor}, nil
	case .Commit:
		return Commit_Step{token_text(tokens[0], allocator)}, nil
	case .Cancel:
		return Cancel_Step{}, nil
	case .Focus:
		focused := parse_choice(tokens[0], "on", "off", allocator) or_return
		return Focus_Step{focused}, nil
	case .Expect:
		target, count := parse_selector(tokens, allocator) or_return
		if target.nth != 0 do return nil, "expected a selector without nth, because expect takes count:N"
		return Expect_Step{target, count}, nil
	case .Shot:
		name := parse_output_name(tokens[0], allocator) or_return
		return Shot_Step{name}, nil
	case .Tree:
		name := parse_output_name(tokens[0], allocator) or_return
		return Tree_Step{name}, nil
	}
	return
}

@(private = "file")
parse_type :: proc(rest: string, allocator := context.allocator) -> (action: Action, problem: Problem) {
	if rest == "" do return nil, "expected `type TEXT`, got `type`"
	if rest[0] != '"' do return Type_Step{strings.clone(rest, allocator)}, nil
	tokens := scan_tokens(rest, allocator) or_return
	if len(tokens) != 1 {
		return nil, fmt.aprintf("expected one quoted text after type, got `%s`", rest, allocator = allocator)
	}
	return Type_Step{token_text(tokens[0], allocator)}, nil
}

@(private = "file")
parse_drag :: proc(
	tokens: []Token,
	line: string,
	allocator := context.allocator,
) -> (
	action: Action,
	problem: Problem,
) {
	for token, i in tokens {
		if token.quoted || (token.head != "to" && token.head != "by") do continue
		if i == 0 do break
		from := parse_target(tokens[:i], allocator) or_return
		after := tokens[i + 1:]
		if token.head == "to" {
			if len(after) == 0 do break
			to := parse_target(after, allocator) or_return
			return Drag_Step{from, to}, nil
		}
		if len(after) != 2 do break
		dx := parse_number(after[0], "a horizontal distance", allocator) or_return
		dy := parse_number(after[1], "a vertical distance", allocator) or_return
		return Drag_Step{from, [2]f32{dx, dy}}, nil
	}
	return nil, wrong_usage(VERBS[.Drag], line, allocator)
}

@(private = "file")
parse_target :: proc(tokens: []Token, allocator := context.allocator) -> (target: Selector, problem: Problem) {
	count: Maybe(int)
	target, count = parse_selector(tokens, allocator) or_return
	if count != nil do return {}, "expected a selector without count, because only expect takes count:N"
	return target, nil
}

@(private = "file")
parse_output_name :: proc(token: Token, allocator := context.allocator) -> (name: string, problem: Problem) {
	name = token_text(token, allocator)
	valid := name != ""
	for c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			valid = false
		}
	}
	if !valid {
		return "", fmt.aprintf("expected a name of letters, digits, - and _, got %q", name, allocator = allocator)
	}
	return name, nil
}

@(private = "file")
output_name_problem :: proc(steps: []Step, action: Action, allocator := context.allocator) -> Problem {
	name, kind := output_name(action)
	if name == "" do return nil
	for step in steps {
		other, other_kind := output_name(step.action)
		if other_kind != kind || !strings.equal_fold(other, name) do continue
		return fmt.aprintf("expected a new name, but line %d already writes %q", step.line, name, allocator = allocator)
	}
	return nil
}

@(private = "file")
output_name :: proc(action: Action) -> (name: string, kind: Verb) {
	#partial switch a in action {
	case Shot_Step:
		return a.name, .Shot
	case Tree_Step:
		return a.name, .Tree
	}
	return "", .Wait
}

@(private = "file")
parse_number :: proc(token: Token, what: string, allocator := context.allocator) -> (value: f32, problem: Problem) {
	text := token_text(token, context.temp_allocator)
	number, ok := strconv.parse_f32(text)
	if !ok || number != number || abs(number) > 1e6 {
		return 0, fmt.aprintf("expected %s, got %q", what, text, allocator = allocator)
	}
	return number, nil
}

@(private = "file")
parse_positive :: proc(token: Token, what: string, allocator := context.allocator) -> (value: f32, problem: Problem) {
	value = parse_number(token, what, allocator) or_return
	if value <= 0 do return 0, fmt.aprintf("expected %s above 0, got %v", what, value, allocator = allocator)
	return value, nil
}

@(private)
parse_whole :: proc(token: Token, what: string, allocator := context.allocator) -> (value: int, problem: Problem) {
	text := token_text(token, context.temp_allocator)
	number, ok := strconv.parse_int(text, 10)
	if !ok || number < 0 || number > 1_000_000_000 {
		return 0, fmt.aprintf("expected %s, got %q", what, text, allocator = allocator)
	}
	return number, nil
}

@(private)
parse_choice :: proc(
	token: Token,
	yes, no: string,
	allocator := context.allocator,
) -> (
	is_yes: bool,
	problem: Problem,
) {
	text := token_text(token, context.temp_allocator)
	if text == yes do return true, nil
	if text == no do return false, nil
	return false, fmt.aprintf("expected %s or %s, got %q", yes, no, text, allocator = allocator)
}

@(private = "file")
scan_arguments :: proc(
	spec: Command_Spec,
	rest, line: string,
	allocator := context.allocator,
) -> (
	tokens: []Token,
	problem: Problem,
) {
	tokens = scan_tokens(rest, allocator) or_return
	if len(tokens) >= spec.min_args && (spec.max_args == ANY_COUNT || len(tokens) <= spec.max_args) do return
	return nil, wrong_usage(spec, line, allocator)
}

@(private = "file")
wrong_usage :: proc(spec: Command_Spec, line: string, allocator := context.allocator) -> Problem {
	return fmt.aprintf("expected `%s`, got `%s`", spec.usage, strings.trim_space(line), allocator = allocator)
}

@(private = "file")
command_names :: proc(commands: []Command_Spec) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for spec in VERBS do append(&names, spec.name)
	for spec in commands do append(&names, spec.name)
	return strings.join(names[:], ", ", context.temp_allocator)
}

@(private = "file")
on_rune_boundary :: proc(text: string, at: int) -> bool {
	if at < 0 || at > len(text) do return false
	return at == len(text) || text[at] & 0xC0 != 0x80
}

@(private = "file")
typed_plainly :: proc(text: string) -> bool {
	if text == "" || text[0] == '"' || strings.trim_space(text) != text do return false
	return !strings.contains_any(text, "\n\r")
}
