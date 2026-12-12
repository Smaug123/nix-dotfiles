"""Makes a Rider "This computer" settings file (GlobalSettingsStorage.DotSettings) inject a
Nix-managed settings file as a read-only layer, without touching anything else in it.

Rider owns and rewrites the host file, so we only ever add the handful of keys that mount our
layer, and only when they're absent. If the host file already mounts a layer under our ID with a
different path, or isn't a settings file we recognise, we refuse rather than guess.

Usage: inject_layer.py HOST_FILE LAYER_ID LAYER_PATH
"""

import os
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from typing import Optional, Union
from xml.sax.saxutils import escape

XAML_NS = "http://schemas.microsoft.com/winfx/2006/xaml"
WPF_NS = "http://schemas.microsoft.com/winfx/2006/xaml/presentation"
CLOSING_TAG = "</wpf:ResourceDictionary>"
BOM = "﻿"
HEADER = (
    '<wpf:ResourceDictionary xml:space="preserve" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" '
    'xmlns:s="clr-namespace:System;assembly=mscorlib" xmlns:ss="urn:shemas-jetbrains-com:settings-storage-xaml" '
    'xmlns:wpf="http://schemas.microsoft.com/winfx/2006/xaml/presentation">'
)
INJECTED = "/Default/Environment/InjectedLayers"


@dataclass(frozen=True)
class Layer:
    id: str  # 32 upper-case hex digits, as Rider writes them
    path: str  # absolute

    def __post_init__(self):
        assert re.fullmatch(r"[0-9A-F]{32}", self.id), f"bad layer ID {self.id!r}"
        assert os.path.isabs(self.path), f"layer path must be absolute: {self.path!r}"

    def entries(self) -> dict[str, tuple[str, str]]:
        """Key -> (type, value) for the keys that mount this layer."""
        file_key = f"{INJECTED}/FileInjectedLayer/={self.id}"
        custom_key = f"{INJECTED}/InjectedLayerCustomization/=File{self.id}"
        return {
            f"{file_key}/@KeyIndexDefined": ("Boolean", "True"),
            f"{file_key}/AbsolutePath/@EntryValue": ("String", self.path),
            f"{custom_key}/@KeyIndexDefined": ("Boolean", "True"),
            f"{custom_key}/RelativePriority/@EntryValue": ("Double", "1"),
        }

    def owns(self, key: str) -> bool:
        return key.startswith(f"{INJECTED}/FileInjectedLayer/={self.id}/") or key.startswith(
            f"{INJECTED}/InjectedLayerCustomization/=File{self.id}/"
        )


@dataclass(frozen=True)
class Unchanged:
    pass


@dataclass(frozen=True)
class Write:
    content: str


@dataclass(frozen=True)
class Refuse:
    reason: str


Plan = Union[Unchanged, Write, Refuse]


def render(entries: dict[str, tuple[str, str]]) -> str:
    return "".join(
        f'\n\t<s:{ty} x:Key="{escape(key, {chr(34): "&quot;"})}">{escape(value)}</s:{ty}>'
        for key, (ty, value) in entries.items()
    )


def parse(text: str) -> Union[dict[str, tuple[str, str]], Refuse]:
    """Key -> (type, value) for every entry in a settings file."""
    try:
        root = ET.fromstring(text.removeprefix(BOM))
    except ET.ParseError as e:
        return Refuse(f"not well-formed XML: {e}")
    if root.tag != f"{{{WPF_NS}}}ResourceDictionary":
        return Refuse(f"unexpected root element {root.tag}")
    entries = {}
    for child in root:
        key = child.get(f"{{{XAML_NS}}}Key")
        if key is None:
            return Refuse(f"entry without x:Key: {child.tag}")
        if key in entries:
            return Refuse(f"duplicate key {key}")
        entries[key] = (child.tag.rpartition("}")[2], child.text or "")
    return entries


def plan(existing: Optional[str], layer: Layer) -> Plan:
    """What to do to a host file whose current text is `existing` (None if it doesn't exist)."""
    ours = layer.entries()
    if existing is None:
        result = Write(HEADER + render(ours) + CLOSING_TAG)
        assert parse(result.content) == ours
        return result

    entries = parse(existing)
    if isinstance(entries, Refuse):
        return entries
    path_key = f"{INJECTED}/FileInjectedLayer/={layer.id}/AbsolutePath/@EntryValue"
    if path_key in entries:
        if entries[path_key] == ("String", layer.path):
            # Already mounted. Leave any customisation Rider has made (e.g. switching it off) alone.
            return Unchanged()
        return Refuse(f"layer {layer.id} is already mounted from {entries[path_key][1]!r}, not {layer.path!r}")
    if any(layer.owns(key) for key in entries):
        return Refuse(f"file has partial keys for layer {layer.id}; remove them in Rider's Settings Layers dialog")

    # Insert textually, so that everything Rider wrote is preserved byte-for-byte.
    body = existing.rstrip()
    if not body.endswith(CLOSING_TAG):
        return Refuse(f"file does not end with {CLOSING_TAG}")
    trailing = existing[len(body):]
    result = Write(body[: -len(CLOSING_TAG)] + render(ours) + CLOSING_TAG + trailing)
    assert parse(result.content) == entries | ours
    return result


def main(host: str, layer: Layer) -> int:
    if os.path.islink(host):
        print(f"{host}: refusing to edit a symlink; Rider needs to own this file", file=sys.stderr)
        return 1
    try:
        with open(host, encoding="utf-8", newline="") as f:
            existing: Optional[str] = f.read()
    except FileNotFoundError:
        existing = None

    match plan(existing, layer):
        case Unchanged():
            return 0
        case Refuse(reason):
            print(f"{host}: {reason}", file=sys.stderr)
            return 1
        case Write(content):
            directory = os.path.dirname(host)
            fd, tmp = tempfile.mkstemp(dir=directory, prefix=".GlobalSettingsStorage.", suffix=".tmp")
            try:
                with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
                    f.write(content)
                if existing is not None:
                    os.chmod(tmp, os.stat(host).st_mode & 0o7777)
                else:
                    os.chmod(tmp, 0o644)
                os.replace(tmp, host)
            except BaseException:
                os.unlink(tmp)
                raise
            print(f"{host}: injected settings layer {layer.path}")
            return 0


if __name__ == "__main__":
    if len(sys.argv) != 4:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1], Layer(id=sys.argv[2], path=sys.argv[3])))
