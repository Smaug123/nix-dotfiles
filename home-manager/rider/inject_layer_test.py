"""Property tests for inject_layer.py. Run with: python3 -I inject_layer_test.py path/to/inject_layer.py"""

import importlib.util
import os
import sys
import tempfile

from hypothesis import given, settings, strategies as st

# Build machines can be slow and noisy; a deadline would only make the check flaky.
settings.register_profile("nix", deadline=None, database=None)
settings.load_profile("nix")

spec = importlib.util.spec_from_file_location("inject_layer", sys.argv[1])
il = importlib.util.module_from_spec(spec)
spec.loader.exec_module(il)

LAYER = il.Layer(id="3DB2F910D4A24A9BAB44F74BDF0B8CD1", path="/Users/someone/.config/rider/nix.DotSettings")

# Text that may appear in an XML document: no control characters or surrogates.
xml_text = st.text(st.characters(blacklist_categories=("Cc", "Cs")))
key_segment = st.text(st.sampled_from("abcXYZ019_=.-&<>\"' "), min_size=1, max_size=8)
other_id = st.text(st.sampled_from("0123456789ABCDEF"), min_size=32, max_size=32).filter(lambda i: i != LAYER.id)


@st.composite
def entry(draw):
    """A (key, (type, value)) as Rider might write it, including other injected layers."""
    kind = draw(st.sampled_from(["plain", "injected"]))
    if kind == "injected":
        i = draw(other_id)
        key = draw(st.sampled_from([
            f"{il.INJECTED}/FileInjectedLayer/={i}/AbsolutePath/@EntryValue",
            f"{il.INJECTED}/FileInjectedLayer/={i}/@KeyIndexDefined",
            f"{il.INJECTED}/InjectedLayerCustomization/=File{i}/RelativePriority/@EntryValue",
        ]))
    else:
        key = "/Default/" + "/".join(draw(st.lists(key_segment, min_size=1, max_size=4))) + "/@EntryValue"
    return key, (draw(st.sampled_from(["String", "Boolean", "Int64", "Double"])), draw(xml_text))


entries = st.lists(entry(), max_size=12, unique_by=lambda e: e[0]).map(dict)


@st.composite
def host_file(draw, entries=entries):
    """A settings file in the shape Rider writes, with optional BOM and trailing whitespace."""
    es = draw(entries)
    text = (il.BOM if draw(st.booleans()) else "") + il.HEADER + il.render(es)
    text += draw(st.sampled_from(["", "\n"])) + il.CLOSING_TAG + draw(st.sampled_from(["", "\n", "\r\n", "\n\n"]))
    return es, text


def test_keys_match_what_rider_writes():
    """Pinned against the injected-layer keys in dotnet/efcore's EFCore.slnx.DotSettings, which Rider wrote."""
    i = LAYER.id
    assert LAYER.entries() == {
        f"/Default/Environment/InjectedLayers/FileInjectedLayer/={i}/@KeyIndexDefined": ("Boolean", "True"),
        f"/Default/Environment/InjectedLayers/FileInjectedLayer/={i}/AbsolutePath/@EntryValue": ("String", LAYER.path),
        f"/Default/Environment/InjectedLayers/InjectedLayerCustomization/=File{i}/@KeyIndexDefined": ("Boolean", "True"),
        f"/Default/Environment/InjectedLayers/InjectedLayerCustomization/=File{i}/RelativePriority/@EntryValue": ("Double", "1"),
    }


@given(host_file(entries.filter(bool)), st.data())
def test_duplicate_keys_are_refused(case, data):
    es, text = case
    key, (ty, value) = data.draw(st.sampled_from(sorted(es.items())))
    duplicated = text.replace(il.CLOSING_TAG, il.render({key: (ty, value + "x")}) + il.CLOSING_TAG)
    assert isinstance(il.plan(duplicated, LAYER), il.Refuse)


@given(host_file())
def test_parse_roundtrips_generated_files(case):
    es, text = case
    assert il.parse(text) == es


def test_missing_file_gets_exactly_our_keys():
    result = il.plan(None, LAYER)
    assert isinstance(result, il.Write)
    assert il.parse(result.content) == LAYER.entries()
    assert il.plan(result.content, LAYER) == il.Unchanged()


@given(host_file())
def test_injection_adds_exactly_our_keys_and_preserves_the_rest(case):
    es, text = case
    result = il.plan(text, LAYER)
    assert isinstance(result, il.Write), result
    assert il.parse(result.content) == es | LAYER.entries()
    # Everything Rider wrote is still there, byte-for-byte, once our block is taken out again.
    assert result.content.replace(il.render(LAYER.entries()), "", 1) == text


@given(host_file())
def test_injection_is_idempotent(case):
    _, text = case
    once = il.plan(text, LAYER)
    assert isinstance(once, il.Write)
    assert il.plan(once.content, LAYER) == il.Unchanged()


@given(host_file(), st.sampled_from(["IsOn", "RelativePriority"]))
def test_rider_customisations_of_our_layer_are_left_alone(case, setting):
    """Once mounted, Rider may switch our layer off or reorder it; that's the user's choice."""
    es, _ = case
    customised = es | LAYER.entries()
    customised[f"{il.INJECTED}/InjectedLayerCustomization/=File{LAYER.id}/{setting}/@EntryValue"] = ("Boolean", "False")
    text = il.HEADER + il.render(customised) + il.CLOSING_TAG
    assert il.plan(text, LAYER) == il.Unchanged()


@given(host_file(), xml_text.map(lambda p: "/" + p).filter(lambda p: p != LAYER.path))
def test_our_id_mounted_elsewhere_is_refused(case, path):
    es, _ = case
    text = il.HEADER + il.render(es | il.Layer(id=LAYER.id, path=path).entries()) + il.CLOSING_TAG
    assert isinstance(il.plan(text, LAYER), il.Refuse)


@given(host_file(), st.sampled_from(sorted(LAYER.entries())))
def test_partial_keys_for_our_id_are_refused(case, missing):
    es, _ = case
    partial = {k: v for k, v in LAYER.entries().items() if k != missing and "AbsolutePath" not in k}
    text = il.HEADER + il.render(es | partial) + il.CLOSING_TAG
    result = il.plan(text, LAYER)
    assert isinstance(result, il.Refuse), result


@given(host_file(), st.data())
def test_damaged_files_are_never_written(case, data):
    """Truncate a file anywhere before its closing tag: we must refuse, not 'repair' it."""
    _, text = case
    cut = data.draw(st.integers(0, text.rindex(il.CLOSING_TAG) + len(il.CLOSING_TAG) - 1))
    assert isinstance(il.plan(text[:cut], LAYER), il.Refuse)


@given(st.sampled_from([
    '<?xml version="1.0"?><other/>',
    '<wpf:ResourceDictionary xmlns:wpf="http://schemas.microsoft.com/winfx/2006/xaml/presentation"><x/></wpf:ResourceDictionary>',
    il.HEADER + il.CLOSING_TAG + "<!-- trailing -->",
]))
def test_unrecognised_files_are_refused(text):
    assert isinstance(il.plan(text, LAYER), il.Refuse)


@given(host_file(), st.sampled_from([0o600, 0o640, 0o644, 0o664]))
@settings(max_examples=50)
def test_main_writes_through_the_filesystem(case, mode):
    es, text = case
    with tempfile.TemporaryDirectory() as d:
        host = os.path.join(d, "GlobalSettingsStorage.DotSettings")
        with open(host, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.chmod(host, mode)
        assert il.main(host, LAYER) == 0
        with open(host, encoding="utf-8", newline="") as f:
            written = f.read()
        assert il.parse(written) == es | LAYER.entries()
        assert os.stat(host).st_mode & 0o777 == mode
        assert il.main(host, LAYER) == 0
        with open(host, encoding="utf-8", newline="") as f:
            assert f.read() == written
        assert sorted(os.listdir(d)) == ["GlobalSettingsStorage.DotSettings"]


def test_main_refuses_symlinks():
    with tempfile.TemporaryDirectory() as d:
        host = os.path.join(d, "GlobalSettingsStorage.DotSettings")
        os.symlink("/nonexistent/GlobalSettingsStorage.DotSettings", host)
        assert il.main(host, LAYER) == 1
        assert os.readlink(host) == "/nonexistent/GlobalSettingsStorage.DotSettings"


def test_main_creates_missing_file():
    with tempfile.TemporaryDirectory() as d:
        host = os.path.join(d, "GlobalSettingsStorage.DotSettings")
        assert il.main(host, LAYER) == 0
        with open(host, encoding="utf-8") as f:
            assert il.parse(f.read()) == LAYER.entries()


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
        print(f"ok {t.__name__}")
