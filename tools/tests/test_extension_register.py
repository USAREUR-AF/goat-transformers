"""Tests for tools/extension-register.py: every extension key a pack writes
has a register row (spec 0.62, ADR 0007 decision 7). Standard library only."""
import importlib.machinery
import importlib.util
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))


def load():
    path = os.path.join(REPO, "tools", "extension-register.py")
    loader = importlib.machinery.SourceFileLoader("extension_register", path)
    spec = importlib.util.spec_from_loader("extension_register", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


R = load()
TABLE = "| Key | Producer | First seen | Outcome |\n|---|---|---|---|\n"
PACK = ('format %s\nversion 0.1.0\ndistribution public\nsource "s"\nwire xml\nroot r\n'
        'field uid @uid string\nextend %s a/@v float unit m\n')


class Register(unittest.TestCase):
    def root(self, rows, packs):
        d = tempfile.mkdtemp()
        os.makedirs(os.path.join(d, "docs"))
        with open(os.path.join(d, "docs", "extension-register.md"), "w", encoding="utf-8") as f:
            f.write("# Extension register\n\n" + TABLE + rows)
        for name, text in packs.items():
            os.makedirs(os.path.join(d, "packs", name))
            with open(os.path.join(d, "packs", name, "pack.def"), "w", encoding="utf-8") as f:
                f.write(text)
        return d

    def test_a_key_with_a_row_passes(self):
        d = self.root("| `operator_lat` | `p` | 2026-12-16 | open |\n", {"p": PACK % ("p", "operator_lat")})
        self.assertEqual(R.check(d), [])

    def test_a_key_without_a_row_fails(self):
        out = R.check(self.root("", {"p": PACK % ("p", "operator_lat")}))
        self.assertEqual(len(out), 1, out)
        self.assertIn("operator_lat of p has no row", out[0])

    def test_a_row_for_another_producer_does_not_count(self):
        d = self.root("| `operator_lat` | `q` | 2026-12-16 | open |\n", {"p": PACK % ("p", "operator_lat")})
        self.assertEqual(len(R.check(d)), 1)

    def test_conformance_packs_are_not_listed(self):
        d = self.root("", {"conformance-ext-xml": PACK % ("conformance-ext-xml", "probe_v")})
        self.assertEqual(R.check(d), [])

    def test_an_empty_outcome_and_a_bad_key_fail(self):
        d = self.root("| `Bad-Key` | `p` | 2026-12-16 | open |\n| `ok_key` | `p` | 2026-12-16 |  |\n", {})
        out = R.check(d)
        self.assertEqual(len(out), 2, out)

    def test_a_commented_extend_line_is_not_read(self):
        d = self.root("", {"p": (PACK % ("p", "x")).replace("extend", "# extend")})
        self.assertEqual(R.check(d), [])

    def test_the_repository_register_passes(self):
        self.assertEqual(R.check(REPO), [])


if __name__ == "__main__":
    unittest.main()
