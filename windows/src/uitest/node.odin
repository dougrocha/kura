package uitest

import "core:fmt"
import "core:strings"

Rect :: struct {
	x, y, w, h: f32,
}

Node_Flag :: enum u8 {
	Disabled,
	Focused,
	Checked,
	Selected,
	Expanded,
}

Node_Flags :: bit_set[Node_Flag;u8]

Node :: struct {
	id:    string,
	role:  string,
	name:  string,
	text:  string,
	rect:  Rect,
	depth: int,
	flags: Node_Flags,
}

Field :: enum u8 {
	Role,
	Id,
	Name,
	Text,
}

Condition :: struct {
	field:    Field,
	contains: bool,
	value:    string,
}

Selector :: struct {
	conditions: []Condition,
	tested:     Node_Flags,
	wanted:     Node_Flags,
	nth:        int,
}

LISTED_NODES :: 8

@(rodata)
FIELD_NAMES := [Field]string {
	.Role = "role",
	.Id   = "id",
	.Name = "name",
	.Text = "text",
}

@(rodata)
FLAG_NAMES := [Node_Flag]string {
	.Disabled = "disabled",
	.Focused  = "focused",
	.Checked  = "checked",
	.Selected = "selected",
	.Expanded = "expanded",
}

SELECTOR_FIELDS :: "role, id, name, text, disabled, focused, checked, selected, expanded, nth, count"

node_field :: proc(n: Node, field: Field) -> string {
	switch field {
	case .Role:
		return n.role
	case .Id:
		return n.id
	case .Name:
		return n.name
	case .Text:
		return n.text
	}
	return ""
}

node_matches :: proc(n: Node, s: Selector) -> bool {
	for c in s.conditions {
		value := node_field(n, c.field)
		if c.contains {
			if !strings.contains(value, c.value) do return false
		} else if value != c.value {
			return false
		}
	}
	return n.flags & s.tested == s.wanted
}

find_nodes :: proc(nodes: []Node, s: Selector, allocator := context.allocator) -> []Node {
	found := make([dynamic]Node, allocator)
	for n in nodes do if node_matches(n, s) do append(&found, n)
	if s.nth == 0 do return found[:]
	if s.nth > len(found) do return nil
	return found[s.nth - 1:s.nth]
}

dump_tree :: proc(nodes: []Node, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for n in nodes {
		for _ in 0 ..< n.depth do strings.write_string(&b, "  ")
		write_node(&b, n)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

write_node :: proc(b: ^strings.Builder, n: Node) {
	first := true
	for field in Field {
		value := node_field(n, field)
		if value != "" do write_field(b, &first, field, ':', value)
	}
	for flag in Node_Flag {
		if flag not_in n.flags do continue
		separate(b, &first)
		fmt.sbprintf(b, "%s:yes", FLAG_NAMES[flag])
	}
}

write_selector :: proc(b: ^strings.Builder, s: Selector) {
	first := true
	for c in s.conditions do write_field(b, &first, c.field, '~' if c.contains else ':', c.value)
	for flag in Node_Flag {
		if flag not_in s.tested do continue
		separate(b, &first)
		fmt.sbprintf(b, "%s:%s", FLAG_NAMES[flag], "yes" if flag in s.wanted else "no")
	}
	if s.nth != 0 {
		separate(b, &first)
		fmt.sbprintf(b, "nth:%d", s.nth)
	}
}

selector_text :: proc(s: Selector, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_selector(&b, s)
	return strings.to_string(b)
}

@(private)
parse_selector :: proc(
	tokens: []Token,
	allocator := context.allocator,
) -> (
	s: Selector,
	count: Maybe(int),
	problem: Problem,
) {
	conditions := make([dynamic]Condition, allocator)
	fields: bit_set[Field]
	each: for token in tokens {
		cut := strings.index_any(token.head, ":~")
		if cut <= 0 {
			got := token_text(token, context.temp_allocator)
			problem = fmt.aprintf(`expected FIELD:VALUE such as name:"Copy", got %q`, got, allocator = allocator)
			return
		}
		key := token.head[:cut]
		contains := token.head[cut] == '~'
		value := Token {
			head   = token.head[cut + 1:],
			value  = token.value,
			quoted = token.quoted,
		}
		for name, field in FIELD_NAMES {
			if name != key do continue
			if field in fields do return {}, nil, repeated_field(key, allocator)
			fields += {field}
			append(&conditions, Condition{field, contains, token_text(value, allocator)})
			continue each
		}
		if contains {
			problem = fmt.aprintf("expected role, id, name or text before ~, got %q", key, allocator = allocator)
			return
		}
		for name, flag in FLAG_NAMES {
			if name != key do continue
			if flag in s.tested do return {}, nil, repeated_field(key, allocator)
			s.tested += {flag}
			yes := parse_choice(value, "yes", "no", allocator) or_return
			if yes do s.wanted += {flag}
			continue each
		}
		switch key {
		case "nth":
			if s.nth != 0 do return {}, nil, repeated_field(key, allocator)
			s.nth = parse_whole(value, "a position", allocator) or_return
			if s.nth == 0 do return {}, nil, "expected a position from 1, got \"0\""
		case "count":
			if count != nil do return {}, nil, repeated_field(key, allocator)
			count = parse_whole(value, "a count", allocator) or_return
		case:
			problem = fmt.aprintf("expected a field (%s), got %q", SELECTOR_FIELDS, key, allocator = allocator)
			return
		}
	}
	s.conditions = conditions[:]
	if len(s.conditions) == 0 && s.tested == {} {
		return {}, nil, "expected at least one of role, id, name, text or a state in the selector"
	}
	return
}

@(private)
describe_nodes :: proc(nodes: []Node) -> string {
	b := strings.builder_make(context.temp_allocator)
	for n, i in nodes {
		if i == LISTED_NODES {
			fmt.sbprintf(&b, "; and %d more", len(nodes) - LISTED_NODES)
			break
		}
		if i > 0 do strings.write_string(&b, "; ")
		write_node(&b, n)
	}
	return strings.to_string(b)
}

@(private)
describe_nearest :: proc(nodes: []Node, s: Selector) -> string {
	identity := make([dynamic]Condition, context.temp_allocator)
	for c in s.conditions do if c.field != .Text do append(&identity, c)
	if len(identity) > 0 {
		near := find_nodes(nodes, {conditions = identity[:]}, context.temp_allocator)
		if len(near) > 0 do return describe_nodes(near)
	}
	named := make([dynamic]Node, context.temp_allocator)
	for n in nodes do if n.name != "" || n.id != "" do append(&named, n)
	if len(named) == 0 do return "none, and no node in the tree has a name or an id"
	return fmt.tprintf("none; the tree has %s", describe_nodes(named[:]))
}

@(private = "file")
write_field :: proc(b: ^strings.Builder, first: ^bool, field: Field, relation: rune, value: string) {
	separate(b, first)
	strings.write_string(b, FIELD_NAMES[field])
	strings.write_rune(b, relation)
	if field == .Role || field == .Id {
		write_token(b, value)
	} else {
		write_quoted(b, value)
	}
}

@(private = "file")
repeated_field :: proc(key: string, allocator := context.allocator) -> string {
	return fmt.aprintf("expected each field once, got %s twice", key, allocator = allocator)
}

@(private = "file")
separate :: proc(b: ^strings.Builder, first: ^bool) {
	if !first^ do strings.write_byte(b, ' ')
	first^ = false
}
