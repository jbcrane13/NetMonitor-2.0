"""Fixtures for audit-identifiers.py. Run: python3 -m unittest scripts/accessibility/test_audit.py"""
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("aud", Path(__file__).with_name("audit-identifiers.py"))
aud = importlib.util.module_from_spec(spec)
spec.loader.exec_module(aud)


def kinds(src, macos=True):
    return [(f[0], f[2]) for f in aud.audit_source(src, macos)]


class Controls(unittest.TestCase):
    def test_button_without_id_is_reported(self):
        self.assertEqual(kinds('Button("Go") { go() }'), [("UNIDENTIFIED", "Button")])

    def test_button_with_id_after_label_closure_passes(self):
        self.assertEqual(kinds('Button { go() } label: { Text("Go") }\n.buttonStyle(.plain)\n.accessibilityIdentifier("x_button_go")'), [])

    def test_id_on_a_view_inside_the_label_does_not_count(self):
        self.assertEqual(kinds('Button { go() } label: { Text("Go").accessibilityIdentifier("x_label_go") }'), [("UNIDENTIFIED", "Button")])

    def test_id_inside_a_presentation_closure_does_not_count(self):
        for mod in ("contextMenu", "sheet(isPresented: $s)", "popover(isPresented: $p)", "alert(\"t\", isPresented: $a)",
                    "confirmationDialog(\"t\", isPresented: $c)", "toolbar"):
            src = 'Button("Go") { go() }\n.%s { Button("In") { }.accessibilityIdentifier("x_button_in") }' % mod
            self.assertIn(("UNIDENTIFIED", "Button"), kinds(src), mod)

    def test_each_control_shape(self):
        for view in ('Toggle("t", isOn: $on)', 'Picker("p", selection: $s) { Text("a") }', 'TextField("f", text: $t)',
                     'SecureField("f", text: $t)', 'Slider(value: $v)', 'Stepper("s", value: $v)', 'Menu("m") { }',
                     'NavigationLink(value: x) { Text("n") }', 'PhotosPicker(selection: $item, matching: .images) { Text("p") }',
                     'DisclosureGroup("d") { Text("c") }', 'DatePicker("d", selection: $d)', 'Link("l", destination: url)'):
            self.assertEqual(len(kinds(view)), 1, view)
            self.assertEqual(kinds(view + '\n.accessibilityIdentifier("x_y_z")'), [], view)

    def test_alert_actions_and_exemptions_are_skipped(self):
        self.assertEqual(kinds('Button("OK") {}'), [])
        self.assertEqual(kinds('Button("Cancel", role: .cancel) {}'), [])
        self.assertEqual(kinds('Button("Go") { } // a11y-exempt: system menu'), [])

    def test_declarations_and_comments_are_ignored(self):
        self.assertEqual(kinds('struct Button { }\n// Button("x") {}'), [])


class Gestures(unittest.TestCase):
    def test_tappable_row_needs_an_id(self):
        self.assertEqual(kinds('Row()\n    .onTapGesture { sel() }'), [("UNIDENTIFIED", "onTapGesture")])
        self.assertEqual(kinds('Row()\n    .onTapGesture { sel() }\n    .accessibilityIdentifier("x_row_a")'), [])
        self.assertEqual(kinds('Row()\n    .accessibilityIdentifier("x_row_a")\n    .onTapGesture { sel() }'), [])

    def test_gesture_modifier(self):
        self.assertEqual(kinds('Canvas()\n    .gesture(tap)'), [("UNIDENTIFIED", "gesture")])


class Containers(unittest.TestCase):
    BODY = '{ Button("A") {}.accessibilityIdentifier("x_button_a") }'

    def test_container_over_identified_child_needs_contain(self):
        self.assertEqual(kinds('VStack ' + self.BODY + '\n.accessibilityIdentifier("x_card_a")'), [("CONTAINER", "VStack")])
        ok = 'VStack ' + self.BODY + '\n.accessibilityElement(children: .contain)\n.accessibilityLabel("A")\n.accessibilityIdentifier("x_card_a")'
        self.assertEqual(kinds(ok), [])

    def test_combine_and_ignore_hide_children(self):
        for mode in (".combine", ".ignore"):
            src = 'HStack ' + self.BODY + '\n.accessibilityElement(children: %s)\n.accessibilityIdentifier("x_card_a")' % mode
            self.assertEqual(kinds(src), [("CONTAINER", "HStack")], mode)

    def test_each_container_shape(self):
        for view in ("ScrollView", "List", "Form", "Section", "ZStack", "LazyVStack", "ForEach(items)"):
            name = view.split("(")[0]
            src = view + ' ' + self.BODY + '\n.accessibilityIdentifier("x_list_a")'
            self.assertEqual(kinds(src), [("CONTAINER", name)], view)

    def test_toolbar_id_is_not_the_containers_own(self):
        src = 'VStack ' + self.BODY + '\n.toolbar { ToolbarItem { Button("Add") { }.accessibilityIdentifier("x_button_add") } }'
        self.assertEqual(kinds(src), [])

    def test_container_without_identified_children_is_fine(self):
        self.assertEqual(kinds('VStack { Text("a") }\n.accessibilityIdentifier("x_card_a")'), [])

    def test_ios_has_no_container_rule(self):
        self.assertEqual(kinds('VStack ' + self.BODY + '\n.accessibilityIdentifier("x_card_a")', macos=False), [])


class Allowlist(unittest.TestCase):
    SRC = 'func a() { Button("Go") { } }\nfunc b() { Button("Go") { } }\nfunc b2() { Button("Go") { } }'

    def rows(self):
        return [("f.swift", k, f) for k, f in aud.keyed("f.swift", aud.audit_source(self.SRC, True))]

    def test_keys_are_unique_and_name_the_enclosing_symbol(self):
        keys = [r[1] for r in self.rows()]
        self.assertEqual(len(keys), len(set(keys)))
        keys = [r[1] for r in [("f", k, f) for k, f in aud.keyed("f", aud.audit_source('var a: some View {\n    Button("Go") { }\n}\nvar b: some View {\n    Button("Go") { }\n}', True))]]
        self.assertTrue(keys[0].split("::")[2] == "a" and keys[1].split("::")[2] == "b")

    def test_same_symbol_twice_gets_occurrence_indexes(self):
        src = 'var a: some View {\n    Button("Go") { }\n    Button("Go") { }\n}'
        keys = [k for k, _ in aud.keyed("f", aud.audit_source(src, True))]
        self.assertTrue(keys[0].endswith("#1") and keys[1].endswith("#2"))

    def test_a_new_lookalike_is_not_swallowed(self):
        rows = self.rows()
        open_rows, dupes, stale = aud.compare(rows, [rows[0][1]])
        self.assertEqual(len(open_rows), 2)
        self.assertEqual((dupes, stale), ([], []))

    def test_duplicate_and_stale_keys_fail(self):
        rows = self.rows()
        _, dupes, stale = aud.compare(rows, [rows[0][1], rows[0][1], "f.swift::UNIDENTIFIED::gone::Button(\"X\")#1"])
        self.assertEqual(dupes, [rows[0][1]])
        self.assertEqual(stale, ["f.swift::UNIDENTIFIED::gone::Button(\"X\")#1"])


if __name__ == "__main__":
    unittest.main()
