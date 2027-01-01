"""Design values have one source, and app views may not carry their own."""
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import design_tokens


class GeneratedTokenTests(unittest.TestCase):
    def test_generated_files_match_the_json_source(self):
        self.assertEqual(design_tokens.stale_files(ROOT), [])

    def test_a_changed_value_or_hand_edit_is_reported_stale(self):
        source = json.loads((ROOT / design_tokens.SOURCE).read_text())
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'contracts').mkdir()
            (root / design_tokens.SOURCE).write_text(json.dumps(source))
            design_tokens.write(root)
            self.assertEqual(design_tokens.stale_files(root), [])
            generated = root / design_tokens.SWIFT
            generated.write_text(generated.read_text() + '// hand edit\n')
            self.assertEqual(design_tokens.stale_files(root), [design_tokens.SWIFT])
            design_tokens.write(root)
            source['spacing']['md'] = 13
            source['color']['accent']['light'] = '#000000'
            (root / design_tokens.SOURCE).write_text(json.dumps(source))
            self.assertEqual(design_tokens.stale_files(root), [design_tokens.SWIFT, design_tokens.ACCENT])

    def test_base_colors_equal_the_design_document_table(self):
        text = (ROOT / 'docs/design/design-style.md').read_text()
        rows = re.findall(r'^\| `([a-z.]+)` \| `(#[0-9A-F]{6})` \| `(#[0-9A-F]{6})` \|', text, re.M)
        self.assertEqual(len(rows), 10)
        colors = json.loads((ROOT / design_tokens.SOURCE).read_text())['color']
        for name, light, dark in rows:
            self.assertEqual(colors[name], {'light': light, 'dark': dark}, name)

    def test_invalid_values_are_refused(self):
        for color in ('#FFF', 'FFFFFF', '#GGGGGG', 12):
            with self.subTest(color=color), self.assertRaises(ValueError):
                design_tokens.channels(color)


class HardCodedValueTests(unittest.TestCase):
    def codes(self, source):
        return [code for _, code in design_tokens.hard_coded(source)]

    def test_app_views_use_only_design_values(self):
        sources = design_tokens.view_sources(ROOT)
        self.assertGreaterEqual(len(sources), 5)
        self.assertEqual(design_tokens.scan(ROOT), [])

    def test_bare_numbers_are_found_in_each_layout_call(self):
        for source in ('x.padding(12)', 'x.padding(.horizontal, 12)', 'x.padding(\n  .top,\n  7.5)',
                       'x.padding()', 'x.padding(.top)', 'x.frame(width: 300)', 'x.frame(minWidth: wide ? 300 : a)',
                       'VStack(alignment: .leading, spacing: 8) {}', 'RoundedRectangle(cornerRadius: 10)',
                       'x.cornerRadius(6)', 'x.opacity(0.5)', 'x.lineSpacing(4)', 'x.offset(y: -3)',
                       'x.shadow(radius: 9)', 'x.stroke(a, lineWidth: 0.5)', 'x.animation(.easeOut(duration: 0.12))',
                       'x.defaultSize(width: 1120, height: 720)', 'x.navigationSplitViewColumnWidth(220)',
                       'let gap: CGFloat = 12', 'let gap = CGFloat(12)', 'Spacer(minLength: 8)',
                       'let top: CGFloat = min(12, x)', 'var minLength: CGFloat = max(a, 8)', 'let spacing: CGFloat = f(a) + 12',
                       'x.listRowInsets(EdgeInsets(top: 4, leading: a, bottom: a, trailing: a))',
                       'x.listRowInsets(.init(top: a, leading: 4, bottom: a, trailing: a))',
                       'x.contentMargins(.horizontal, 12)', 'x.contentMargins(wide ? 12 : a)',
                       'x.safeAreaPadding(12)', 'x.safeAreaPadding()', 'x.safeAreaPadding(.top)'):
            with self.subTest(source=source):
                self.assertEqual(self.codes(source), ['BARE_NUMBER'])

    def test_bare_fonts_and_colors_are_found(self):
        for source in ('x.font(.title2)', 'x.font(.system(size: 13))', 'x.font(Font.body)'):
            with self.subTest(source=source):
                self.assertEqual(self.codes(source), ['BARE_FONT'])
        for source in ('Color(red: r, green: g, blue: b)', 'Color(hex: value)', 'NSColor(name: nil)', 'Color.blue',
                       'x.foregroundStyle(.red)', 'x.tint(.orange)', 'x.fill(.white)', 'x.background(.black)', 'let c = 0x1F6FEB',
                       'NSColor.red', 'NSColor.labelColor', 'x.foregroundStyle(on ? .red : .secondary)',
                       'x.foregroundStyle(on ? .secondary : .red)', 'x.tint(on\n? KoeTokens.Palette.accent.color : .blue)',
                       'let c: Color = on ? .green : a', 'x.foregroundStyle(a ?? .red)', 'x.shadow(color: .black, radius: a)'):
            with self.subTest(source=source):
                self.assertEqual(self.codes(source), ['BARE_COLOR'])

    def test_tokens_semantic_styles_comments_and_text_are_accepted(self):
        for source in ('x.padding(KoeTokens.Spacing.md)', 'x.padding(.top, KoeTokens.Spacing.md)',
                       'x.frame(maxWidth: .infinity)', 'VStack(spacing: 0) {}', 'x.font(KoeFont.listTitle)',
                       'x.foregroundStyle(KoeTokens.Palette.textSecondary.color)', 'x.background(.bar)', '// x.padding(12)',
                       'Spacer(minLength: 0)', 'Spacer(minLength: KoeTokens.Spacing.md)', 'EdgeInsets()',
                       'EdgeInsets(top: KoeTokens.Spacing.md, leading: 0, bottom: 0, trailing: 0)',
                       'x.contentMargins(.horizontal, KoeTokens.Spacing.md)', 'x.safeAreaPadding(KoeTokens.Spacing.md)',
                       'x.foregroundStyle(on ? .primary : .secondary)', 'pixel?.red',
                       'x.foregroundStyle(on ? KoeTokens.Palette.errorText.color : KoeTokens.Palette.accent.color)',
                       '/* Color.red */', 'Text("x.padding(12) Color.red")', 'Text("""\nColor.red\n""")'):
            with self.subTest(source=source):
                self.assertEqual(self.codes(source), [])

    def test_pale_secondary_text_is_found(self):
        for source in ('x.foregroundStyle(.secondary)', 'x.foregroundStyle( .secondary )', 'x.foregroundColor(.secondary)',
                       'x.foregroundStyle(Color.secondary)'):
            with self.subTest(source=source):
                self.assertEqual(self.codes(source), ['PALE_TEXT'])

    def test_line_numbers_survive_comments_and_strings(self):
        self.assertEqual(design_tokens.hard_coded('// a\nText("b")\n/* c\n */\nx.padding(3)'), [(5, 'BARE_NUMBER')])
        self.assertEqual(design_tokens.hard_coded('x.tint(on\n  ? .red\n  : a)'), [(2, 'BARE_COLOR')])


if __name__ == '__main__':
    unittest.main()
