"""Spec 0.62, extension entries: the checks of Encode, which no conversion
vector can reach (decode gives only valid entries), and ruling 17."""

import copy
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "src"))
PACKS = os.path.normpath(os.path.join(HERE, "..", "..", "..", "packs"))

from goat_transformers import (  # noqa: E402
    Engine, ExtensionInvalid, ExtensionTooLarge, Item, TransformEncodeFailure,
)

XML = "conformance-ext-xml-carry"
JSON = "conformance-ext-json-carry"
MSG = (
    '<msg id="c1"><pos lat="30.5" lon="-85.5"/><detail><ext>'
    '<entry key="a" type="int" value="1" source="s/1" producer="p@1"/>'
    '</ext></detail></msg>'
)


def _entry(**fields):
    item = Item()
    item.fields.update(fields)
    return item


class TestExtensionEncode(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = Engine.from_dir(PACKS, packs_only=[XML, JSON])
        cls.base = cls.engine.decode(XML, MSG)

    def entity(self, *entries):
        ent = copy.deepcopy(self.base)
        if entries:
            ent.lists["extensions"] = list(entries)
        return ent

    def good(self, **over):
        fields = dict(ext_key="k", ext_type="int", ext_int=5, ext_source="s/1", ext_producer="p@1")
        fields.update(over)
        return _entry(**{k: v for k, v in fields.items() if v is not None})

    def assert_refused(self, err, *entries):
        for fmt in (XML, JSON):
            with self.assertRaises(err, msg=fmt):
                self.engine.encode(fmt, self.entity(*entries))

    def test_valid_entries_written(self):
        out = self.engine.encode(JSON, self.entity(self.good(), self.good(ext_key="t", ext_type="text",
                                                                          ext_int=None, ext_text="x")))
        self.assertIn(b'"ext":[{"key":"k","type":"int","value":5,"source":"s/1","producer":"p@1"}', out)

    def test_ruling_17_field_failure_before_entry_error(self):
        ent = self.entity(self.good(ext_type="bool"))
        ent.fields["lat"] = float("inf")
        for fmt in (XML, JSON):
            with self.assertRaises(TransformEncodeFailure, msg=fmt):
                self.engine.encode(fmt, ent)

    def test_ruling_5_value_key(self):
        self.assert_refused(ExtensionInvalid, self.good(ext_int=None))  # no value key
        self.assert_refused(ExtensionInvalid, self.good(ext_text="x"))  # a second value key
        self.assert_refused(ExtensionInvalid, self.good(ext_type="text"))  # names the absent ext_text

    def test_ruling_9_strict_entries(self):
        self.assert_refused(ExtensionInvalid, _entry(ext_key="k", ext_type="int", ext_int=5, ext_source="s",
                                                     ext_producer="p", uid="x"))
        self.assert_refused(ExtensionInvalid, self.good(ext_unit=""))

    def test_rules_of_decode(self):
        self.assert_refused(ExtensionInvalid, self.good(ext_key="Bad"))
        self.assert_refused(ExtensionInvalid, self.good(ext_type="bool"))
        self.assert_refused(ExtensionInvalid, self.good(ext_source=None))
        self.assert_refused(ExtensionInvalid, self.good(ext_int=1 << 63))
        self.assert_refused(ExtensionInvalid, self.good(ext_type="float", ext_int=None, ext_float=float("nan")))
        self.assert_refused(ExtensionInvalid, self.good(ext_source=""))
        self.assert_refused(ExtensionTooLarge, self.good(ext_unit="u" * 33))
        self.assert_refused(ExtensionTooLarge, self.good(ext_source="s" * 129))
        self.assert_refused(ExtensionTooLarge, self.good(ext_producer="p" * 65))
        self.assert_refused(ExtensionTooLarge, self.good(ext_type="text", ext_int=None, ext_text="t" * 257))
        # invalid before too-large within one entry (ruling 8)
        self.assert_refused(ExtensionInvalid, self.good(ext_type="bool", ext_unit="u" * 33))

    def test_seventeenth_entry(self):
        self.engine.encode(XML, self.entity(*[self.good() for _ in range(16)]))
        self.assert_refused(ExtensionTooLarge, *[self.good() for _ in range(17)])

    def test_no_entries_no_container(self):
        ent = self.entity()
        ent.lists.pop("extensions", None)
        self.assertNotIn(b"<ext", self.engine.encode(XML, ent))
        ent.lists["extensions"] = []
        self.assertNotIn(b"<ext", self.engine.encode(XML, ent))


if __name__ == "__main__":
    unittest.main()
