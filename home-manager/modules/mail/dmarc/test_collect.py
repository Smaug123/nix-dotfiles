"""Exercise the read-only review archive with synthetic Maildirs."""

from collections import Counter
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
from unittest.mock import patch

from hypothesis import given, settings, strategies as st
import pytest

from collect import collect

NOW = datetime(2026, 2, 1, tzinfo=timezone.utc)
DAY = timedelta(days=1)
BUDGET = 1024 * 1024
FORGED = (
    b"Authentication-Results: mx.example.org; dmarc=pass header.from=reports.example.net\r\n"
    b"X-Original-To: dmarc@example.org\r\n\r\nPRIVATE BODY\r\n"
)


def folders(root: Path) -> tuple[Path, Path]:
    source, state = root / "maildir", root / "state"
    for name in ("tmp", "new", "cur"):
        (source / name).mkdir(parents=True)
    state.mkdir(mode=0o700)
    return source, state


def deliver(path: Path, data: bytes, when: datetime = NOW) -> None:
    path.write_bytes(data)
    os.utime(path, (when.timestamp(), when.timestamp()))


def archive(state: Path) -> Counter[bytes]:
    return Counter(p.read_bytes() for p in (state / "current/messages").iterdir())


def status(state: Path) -> dict[str, object]:
    result: dict[str, object] = json.loads((state / "current/collection.json").read_bytes())
    return result


def test_only_complete_mail_is_copied_and_headers_never_attest_to_delivery(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    deliver(source / "tmp/incomplete", b"partial")
    deliver(source / "new/.pending", b"partial")
    collect(source, state, 90, BUDGET, NOW)
    assert archive(state) == Counter()
    assert status(state)["lastSuccess"] == "2026-02-01T00:00:00Z"

    fresh = source / "new/unread"
    seen = source / "cur/read:2,RS"
    deliver(fresh, FORGED)
    deliver(seen, b"seen")
    fresh.chmod(0o400)
    before = [(p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes(), p.stat().st_mode) for p in (fresh, seen)]
    for day in (1, 2):
        collect(source, state, 90, BUDGET, NOW + day * DAY)
        assert archive(state) == Counter([FORGED, b"seen"])
        assert status(state) == {
            "mode": "review",
            "sourceSha256": hashlib.sha256(os.fsencode(source.resolve())).hexdigest(),
            "lastSuccess": f"2026-02-0{day + 1}T00:00:00Z",
            "messages": 2,
            "bytes": len(FORGED) + 4,
        }
        assert sorted(p.name for p in (state / "current").iterdir()) == ["collection.json", "messages"]
        for p in (state / "current").rglob("*"):
            assert stat.S_IMODE(p.stat().st_mode) == (0o700 if p.is_dir() else 0o600)
            assert p.stat().st_ino not in (fresh.stat().st_ino, seen.stat().st_ino)
        assert before == [(p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes(), p.stat().st_mode) for p in (fresh, seen)]
        assert {p.name for p in (source / "new").iterdir()} == {"unread", ".pending"}
        assert {p.name for p in (source / "cur").iterdir()} == {"read:2,RS"}


def test_flag_changes_retention_and_restore_apply_only_to_copies(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    deliver(source / "new/one", b"one", NOW - 89 * DAY)
    deliver(source / "new/two", b"two")
    collect(source, state, 90, BUDGET, NOW)
    names = sorted(p.name for p in (state / "current/messages").iterdir())
    (source / "new/one").rename(source / "cur/one:2,FS")
    (source / "new/two").unlink()
    collect(source, state, 90, BUDGET, NOW)
    assert sorted(p.name for p in (state / "current/messages").iterdir()) == names
    restored = tmp_path / "restored"
    shutil.copytree(state, restored, symlinks=True)
    assert archive(restored) == Counter([b"one", b"two"])
    collect(source, restored, 90, BUDGET, NOW + DAY)
    assert archive(restored) == Counter([b"two"])
    assert (source / "cur/one:2,FS").read_bytes() == b"one"
    collect(source, restored, 90, BUDGET, NOW + 90 * DAY)
    assert archive(restored) == Counter()
    assert not any(p.suffix == ".eml" for p in restored.rglob("*"))


def test_quota_failure_and_interruption_do_not_publish_or_advance_success(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    deliver(source / "new/first", b"12345")
    collect(source, state, 90, 5, NOW)
    previous = status(state)
    deliver(source / "new/next", b"678")
    with pytest.raises(ValueError):
        collect(source, state, 90, 7, NOW + DAY)
    assert status(state) == previous
    assert archive(state) == Counter([b"12345"])
    with patch("collect.os.replace", side_effect=InterruptedError):
        with pytest.raises(InterruptedError):
            collect(source, state, 90, 8, NOW + DAY)
    assert status(state) == previous
    assert archive(state) == Counter([b"12345"])
    collect(source, state, 90, 8, NOW + 2 * DAY)
    clean = tmp_path / "clean"
    clean.mkdir(mode=0o700)
    collect(source, clean, 90, 8, NOW + 2 * DAY)
    assert archive(clean) == archive(state) == Counter([b"12345", b"678"])
    assert status(clean) == status(state)


def test_cleanup_failure_after_publication_is_visible_and_retried(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    source, state = folders(tmp_path)
    deliver(source / "new/first", b"keep until tomorrow", NOW - 89 * DAY)
    collect(source, state, 90, BUDGET, NOW)
    with patch("collect.shutil.rmtree", side_effect=PermissionError("PRIVATE")):
        collect(source, state, 90, BUDGET, NOW + DAY)
    assert archive(state) == Counter()
    assert status(state)["lastSuccess"] == "2026-02-02T00:00:00Z"
    warning = capsys.readouterr().err
    assert "cleanup" in warning and "PRIVATE" not in warning
    collect(source, state, 90, BUDGET, NOW + 2 * DAY)
    assert not list(state.rglob("*.eml"))


def test_a_changed_delivery_or_incomplete_restore_cannot_silently_replace_a_copy(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    deliver(source / "new/one", b"first")
    collect(source, state, 90, BUDGET, NOW)
    previous = status(state)
    deliver(source / "cur/one:2,S", b"other")
    with pytest.raises(ValueError):
        collect(source, state, 90, BUDGET, NOW + DAY)
    assert status(state) == previous
    assert archive(state) == Counter([b"first"])

    restored = tmp_path / "incomplete"
    shutil.copytree(state, restored, symlinks=True)
    next((restored / "current/messages").iterdir()).unlink()
    (source / "cur/one:2,S").unlink()
    with pytest.raises(ValueError):
        collect(source, restored, 90, BUDGET, NOW + DAY)
    assert status(restored) == previous


def test_do_not_follow_links_or_write_into_the_source(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    private = tmp_path / "PRIVATE"
    deliver(private, b"secret")
    with pytest.raises(ValueError):
        collect(source, source / "cur", 90, BUDGET, NOW)
    assert not list((source / "cur").iterdir())
    state.chmod(0o755)
    with pytest.raises(ValueError):
        collect(source, state, 90, BUDGET, NOW)
    state.chmod(0o700)
    link = source / "new/link"
    link.symlink_to(private)
    with pytest.raises((ValueError, OSError)):
        collect(source, state, 90, BUDGET, NOW)
    assert not (state / "current").exists()
    link.unlink()
    (source / "cur").rmdir()
    (source / "cur").symlink_to(tmp_path, target_is_directory=True)
    with pytest.raises((ValueError, OSError)):
        collect(source, state, 90, BUDGET, NOW)
    assert private.read_bytes() == b"secret"


def run_cli(home: Path, *args: Path) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(["dmarc-collect", *args], env=dict(os.environ, HOME=str(home)), capture_output=True)


def test_mac_command_requires_one_explicit_maildir_and_publishes_privately(tmp_path: Path) -> None:
    home = tmp_path / "test home"
    home.mkdir()
    state = home / "Library/Application Support/DMARC Collection"
    source, _ = folders(home / "report folder")
    (source / "new/message").write_bytes(FORGED)
    for args in [(), (source, source)]:
        result = run_cli(home, *args)
        assert result.returncode == 2 and b"Usage" in result.stderr
        assert not state.exists()
    result = run_cli(home, source)
    assert result.returncode == 0, result.stderr
    assert stat.S_IMODE(state.stat().st_mode) == 0o700
    assert archive(state) == Counter([FORGED])
    assert status(state)["mode"] == "review"
    assert run_cli(home, source).returncode == 0
    assert archive(state) == Counter([FORGED])

    previous = status(state)
    (source / "new/PRIVATE").mkdir()
    failure = run_cli(home, source)
    assert failure.returncode == 1 and failure.stdout == b""
    assert b"PRIVATE" not in failure.stderr and b"Traceback" not in failure.stderr
    assert status(state) == previous


def test_switching_maildirs_cannot_mix_mail_in_the_shared_archive(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    other, _ = folders(tmp_path / "other")
    deliver(source / "new/report", FORGED)
    deliver(other / "new/another", b"other account")
    collect(source, state, 90, BUDGET, NOW)
    previous = status(state)
    with pytest.raises(ValueError):
        collect(other, state, 90, BUDGET, NOW + DAY)
    assert status(state) == previous
    assert archive(state) == Counter([FORGED])


def test_an_interrupted_first_run_can_restart_but_a_lost_pointer_requires_recovery(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    original = source / "new/message"
    deliver(original, FORGED)
    with patch("collect.os.replace", side_effect=KeyboardInterrupt):
        with pytest.raises(KeyboardInterrupt):
            collect(source, state, 90, BUDGET, NOW)
    assert not (state / "current").exists()
    collect(source, state, 90, BUDGET, NOW)
    assert archive(state) == Counter([FORGED])

    # A backup missing the symlink may have the only surviving copy.
    original.unlink()
    published = (state / "current").resolve()
    (state / "current").unlink()
    with pytest.raises(ValueError):
        collect(source, state, 90, BUDGET, NOW + DAY)
    assert [p.read_bytes() for p in (published / "messages").iterdir()] == [FORGED]


def test_unmanaged_state_is_never_replaced_or_cleaned(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    for path in (state / "current", state / ".dmarc-a/notes"):
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"mine")
        with pytest.raises(ValueError):
            collect(source, state, 90, BUDGET, NOW)
        assert path.read_bytes() == b"mine"
        path.unlink()


def test_refuse_a_redirected_previous_archive(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    deliver(source / "new/report", FORGED)
    collect(source, state, 90, BUDGET, NOW)
    messages = state / "current/messages"
    target = tmp_path / "outside"
    messages.rename(target)
    messages.symlink_to(target, target_is_directory=True)
    previous = status(state)
    with pytest.raises(ValueError):
        collect(source, state, 90, BUDGET, NOW + DAY)
    assert status(state) == previous


def test_initialisation_refuses_overlap_and_redirected_state(tmp_path: Path) -> None:
    source, state = folders(tmp_path)
    with pytest.raises(ValueError):
        collect(source, source / "cur/missing/archive", 90, BUDGET, NOW)
    assert not list((source / "cur").iterdir())
    link = tmp_path / "linked state"
    link.symlink_to(state, target_is_directory=True)
    with pytest.raises(ValueError):
        collect(source, link, 90, BUDGET, NOW)
    assert not list(state.iterdir())


# One of every kind in each run, plus arbitrary combinations. Duplicate bytes in different
# deliveries count separately. The reference model uses delivery age, independent of flags.
@settings(max_examples=40, deadline=None, derandomize=True)
@given(st.lists(st.tuples(st.sampled_from(("new", "cur", "tmp")), st.integers(0, 120), st.binary(min_size=1, max_size=32)), max_size=24))
def test_repeated_scans_match_the_delivered_unexpired_messages(samples: list[tuple[str, int, bytes]]) -> None:
    deliveries = [("new", 0, b"same"), ("cur", 89, b"same"), ("tmp", 1, b"hidden"), ("cur", 90, b"expired"), *samples]
    with tempfile.TemporaryDirectory() as temp:
        source, state = folders(Path(temp))
        for i, (folder, age, body) in enumerate(deliveries):
            name = f"{i}:2,S" if folder == "cur" else str(i)
            deliver(source / folder / name, body, NOW - age * DAY)
        for day in (0, 1, 17, 90):
            expected = Counter(body for folder, age, body in deliveries if folder != "tmp" and age + day < 90)
            collect(source, state, 90, BUDGET, NOW + day * DAY)
            assert archive(state) == expected
            assert status(state)["bytes"] == sum(len(body) * n for body, n in expected.items())
