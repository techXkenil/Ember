# -*- coding: utf-8 -*-
"""
android_api.py
Bridge module for Ember Flutter Android via Chaquopy.
Exposes catalog search, home feed, radio/similar, lyrics, and stream resolution.
"""

from __future__ import annotations

import json
import logging
import threading
from typing import Any, Dict, List, Optional

try:
    from .catalog import CatalogSource
    from .models import Song
    from .stream import StreamCache, StreamResolver
except ImportError:
    from catalog import CatalogSource
    from models import Song
    from stream import StreamCache, StreamResolver

logging.basicConfig(level=logging.INFO)
log = logging.getLogger("android_api")

try:
    from .recommendation_engine import analyze_history, analyze_taste_profile as _analyze_taste
except ImportError:
    try:
        from recommendation_engine import analyze_history, analyze_taste_profile as _analyze_taste
    except ImportError:
        def analyze_history(h): return "{}"
        def _analyze_taste(h): return "{}"

_thread_local = threading.local()
_shared_stream_cache = StreamCache()


def _get_catalog() -> CatalogSource:
    cat = getattr(_thread_local, "catalog", None)
    if cat is None:
        cat = CatalogSource()
        _thread_local.catalog = cat
    return cat


def _get_stream_resolver() -> StreamResolver:
    resolver = getattr(_thread_local, "stream_resolver", None)
    if resolver is None:
        resolver = StreamResolver(cache=_shared_stream_cache)
        _thread_local.stream_resolver = resolver
    return resolver


def _song_to_dict(song: Song) -> Dict[str, str]:
    return {
        "videoId": str(getattr(song, "video_id", "") or ""),
        "title": str(getattr(song, "title", "") or ""),
        "artist": str(getattr(song, "artist", "") or ""),
        "duration": str(getattr(song, "duration", "") or ""),
        "artworkUrl": str(getattr(song, "artwork_url", "") or ""),
        "type": str(getattr(song, "type", "song") or "song"),
    }


def search(query: str, filter_type: Optional[str] = None) -> List[Dict[str, str]]:
    """Search catalog and return list of song dicts."""
    if not query or not query.strip():
        return []
    try:
        cat = _get_catalog()
        f = filter_type.strip().lower() if filter_type and filter_type.strip() else None
        if f == "all":
            f = None
        results = cat.search(query.strip(), filter_type=f)
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("search failed for %r: %s", query, exc)
        return []


def similar(seed_id: str) -> List[Dict[str, str]]:
    """Get radio / similar tracks for a seed videoId."""
    if not seed_id or not seed_id.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.similar(seed_id.strip())
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("similar failed for %r: %s", seed_id, exc)
        return []


def top_artists() -> List[Dict[str, str]]:
    """Fetch top artists to help with cold-start onboarding."""
    try:
        cat = _get_catalog()
        results = cat.top_artists()
        return [_song_to_dict(s) for s in results if s and s.title]
    except Exception as exc:
        log.error("top_artists failed: %s", exc)
        return []


def get_stream_url(video_id: str, force_refresh: bool = False) -> Dict[str, str]:
    """Resolve direct audio streaming URL using yt-dlp."""
    if not video_id or not video_id.strip():
        return {"url": "", "format": "", "error": "Empty videoId"}
    try:
        clean_id = video_id.strip()
        resolver = _get_stream_resolver()
        if force_refresh:
            resolver.cache.invalidate(clean_id)
        url, err, _ = resolver.resolve(clean_id)
        if url:
            return {"url": url, "format": "audio/mp4", "error": ""}
        return {"url": "", "format": "", "error": err or "Failed to resolve stream"}
    except Exception as exc:
        log.error("get_stream_url failed for %r: %s", video_id, exc)
        return {"url": "", "format": "", "error": str(exc)}


def get_home(recent_ids_str: str = "", *args: Any, **kwargs: Any) -> str:
    """Fetch YTMusic home feed sections plus optional seed-related tracks."""
    try:
        cat = _get_catalog()
        sections_raw = cat.home(limit=10)
        out_sections = []
        for sec in sections_raw:
            if not isinstance(sec, dict):
                continue
            title = str(sec.get("title") or "Recommended")
            raw_tracks = sec.get("tracks") or []
            tracks = []
            for t in raw_tracks:
                if isinstance(t, Song):
                    tracks.append(_song_to_dict(t))
                elif isinstance(t, dict):
                    tracks.append({
                        "videoId": str(t.get("videoId") or t.get("video_id") or ""),
                        "title": str(t.get("title") or ""),
                        "artist": str(t.get("artist") or ""),
                        "duration": str(t.get("duration") or ""),
                        "artworkUrl": str(t.get("artworkUrl") or t.get("artwork_url") or ""),
                        "type": str(t.get("type") or "song"),
                    })
            if tracks:
                out_sections.append({"title": title, "tracks": tracks})

        recent_ids = [r.strip() for r in (recent_ids_str or "").split(",") if r.strip()]
        if recent_ids:
            try:
                related = cat.song_related(recent_ids[0], limit=16)
                if related:
                    out_sections.append({
                        "title": "Inspired by your recent listens",
                        "tracks": [_song_to_dict(s) for s in related if s and s.video_id],
                    })
            except Exception:
                pass

        # Fallback if home feed returns empty sections
        if not out_sections:
            trending = cat.search("trending music", filter_type="songs")
            if trending:
                out_sections.append({
                    "title": "Quick Picks",
                    "tracks": [_song_to_dict(s) for s in trending if s and s.video_id]
                })

        return json.dumps(out_sections)
    except Exception as exc:
        log.error("get_home failed: %s", exc)
        # Attempt fallback to simple search
        try:
            cat = _get_catalog()
            trending = cat.search("popular songs", filter_type="songs")
            if trending:
                return json.dumps([{
                    "title": "Quick Picks",
                    "tracks": [_song_to_dict(s) for s in trending if s and s.video_id]
                }])
        except Exception:
            pass
        return "[]"


def lyrics(video_id: str, title: str = "", artist: str = "", duration: str = "") -> str:
    """Fetch track lyrics."""
    if not video_id and not (title and artist):
        return ""
    try:
        cat = _get_catalog()
        res = cat.lyrics(
            (video_id or "").strip(),
            title=(title or "").strip(),
            artist=(artist or "").strip(),
            duration=(duration or "").strip(),
        )
        return str(res or "")
    except Exception as exc:
        log.error("lyrics failed for %r: %s", video_id, exc)
        return ""


def get_artist_details(browse_id: str) -> str:
    """Fetch artist details JSON."""
    if not browse_id:
        return "{}"
    try:
        cat = _get_catalog()
        data = cat.artist_details(browse_id.strip())
        # Convert song dataclasses to dicts
        for key in ("songs", "albums", "singles"):
            if key in data and isinstance(data[key], list):
                data[key] = [
                    _song_to_dict(x) if isinstance(x, Song) else x
                    for x in data[key]
                ]
        return json.dumps(data)
    except Exception as exc:
        log.error("get_artist_details failed for %r: %s", browse_id, exc)
        return "{}"


def import_playlist(identifier: str) -> str:
    """Import playlist from YouTube or Spotify link / ID and return JSON."""
    if not identifier:
        return json.dumps({"title": "Empty URL", "tracks": []})
    try:
        cat = _get_catalog()
        data = cat.import_playlist(identifier.strip())
        if "tracks" in data and isinstance(data["tracks"], list):
            data["tracks"] = [
                _song_to_dict(x) if isinstance(x, Song) else x
                for x in data["tracks"]
            ]
        return json.dumps(data)
    except Exception as exc:
        log.error("import_playlist failed for %r: %s", identifier, exc)
        return json.dumps({"title": "Failed to import", "tracks": []})

def build_affinity_graph(history_json: str) -> str:
    """Analyze local play history to generate artist affinity graph."""
    if not history_json:
        return "{}"
    try:
        return analyze_history(history_json)
    except Exception as exc:
        log.error("build_affinity_graph failed: %s", exc)
        return "{}"


def analyze_taste_profile(events_json: str) -> str:
    """Analyze timestamped play events into graph, affinities, time buckets, and clusters."""
    if not events_json:
        return "{}"
    try:
        return _analyze_taste(events_json)
    except Exception as exc:
        log.error("analyze_taste_profile failed: %s", exc)
        return "{}"


def related_tracks(video_id: str, limit: int = 24) -> List[Dict[str, str]]:
    """Fetch YouTube Music related tracks for deeper discovery."""
    if not video_id or not video_id.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.song_related(video_id.strip(), limit=int(limit))
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("related_tracks failed for %r: %s", video_id, exc)
        return []


def mood_mix(mood: str, limit: int = 24) -> List[Dict[str, str]]:
    """Fetch curated YouTube Music mood playlist tracks."""
    if not mood or not mood.strip():
        return []
    try:
        cat = _get_catalog()
        results = cat.mood_tracks(mood.strip(), limit=int(limit))
        return [_song_to_dict(s) for s in results if s and s.video_id]
    except Exception as exc:
        log.error("mood_mix failed for %r: %s", mood, exc)
        return []

