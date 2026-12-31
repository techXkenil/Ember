"""No network or account required. Exercise the real shelf parsing code."""

from unittest.mock import Mock

import pytest

from ember.catalog import CatalogSource


def items(prefix, count):
    return [
        {"videoId": f"{prefix}{i}", "title": f"Song {i}", "artists": [{"name": "Demo"}]}
        for i in range(count)
    ]


def catalog_with_related(size):
    cat = CatalogSource.__new__(CatalogSource)
    cat.api = Mock()
    def watch(videoId, limit, radio=False):
        if radio:
            return {"tracks": items("radio", 26)}
        return {} if size is None else {"related": "tab"}
    cat.api.get_watch_playlist.side_effect = watch
    if size is not None:
        cat.api.get_song_related.return_value = [{"contents": items("related", size)}]
    return cat


@pytest.mark.parametrize("size", [None, 0, 3, 12, 32])
def test_android_related_never_repeats_radio(size):
    cat = catalog_with_related(size)
    radio = {t.video_id for t in cat.similar("demo")}
    related = cat.song_related("demo", limit=24, allow_radio_fill=False)
    assert len(related) == min(24, size or 0)
    assert radio.isdisjoint(t.video_id for t in related)
    assert [c.kwargs.get("radio", False)
            for c in cat.api.get_watch_playlist.call_args_list] == [True, False]
    assert cat.api.get_song_related.call_count == int(size is not None)


def test_desktop_default_still_fills_sparse_shelves():
    cat = catalog_with_related(3)
    assert len(cat.song_related("demo")) == 24
    assert cat.api.get_watch_playlist.call_count == 2


def test_failed_lookup_is_not_an_empty_tab(monkeypatch):
    cat = catalog_with_related(3)
    monkeypatch.setattr("ember.catalog.time.sleep", lambda _: None)
    cat.api.get_song_related.side_effect = TimeoutError()
    with pytest.raises(TimeoutError):
        cat.song_related("demo", allow_radio_fill=False)
    assert cat.api.get_watch_playlist.call_count == 1
