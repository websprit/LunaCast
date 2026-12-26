"""High-level Realtime Voice & Multimodal AI Agent Session (`AgentSession`)."""

from __future__ import annotations

import asyncio
import json
import time
from typing import Any, Awaitable, Callable

from .client import AsyncMoqtClient, RESET_CANCELLED, RxEventTimeline, RxObject, SubgroupStream


class AgentSession:
    """High-level MOQT AI Agent abstraction for a LunaCast room.

    - Publishes AI TTS audio track (`room/<room_id>/<agent_uid>/audio`) and MSF
      `eventtimeline` transcript/status track (`room/<room_id>/<agent_uid>/events`, with `0x7B` header)
    - Automatically discovers and subscribes to human participants' audio and event tracks
      via the room's MSF Catalog (`lunacast/v1/room/<room_id>/catalog`)
    - Supports streaming TTS Subgroup generation with Barge-In interruption:
      when a human participant starts speaking (`voice_activity == True` or `barge_in` event)
      while the AI is speaking, `AgentSession` immediately aborts the active TTS Subgroup via
      QUIC `RESET_STREAM(CANCELLED = 0x0)` so downstream browsers flush their AudioWorklet buffer!
    """

    AUDIO_ALIAS = 1
    EVENTS_ALIAS = 2

    def __init__(
        self,
        client: AsyncMoqtClient,
        room_id: str,
        agent_uid: str = "ai-agent",
        *,
        on_human_audio: Callable[[str, RxObject], Awaitable[None] | None] | None = None,
        on_human_event: Callable[[str, RxEventTimeline], Awaitable[None] | None] | None = None,
        on_barge_in: Callable[[str], Awaitable[None] | None] | None = None,
        auto_barge_in_on_vad: bool = True,
    ) -> None:
        self.client = client
        self.room_id = room_id
        self.agent_uid = agent_uid
        self.agent_ns = f"room/{room_id}/{agent_uid}"
        self.on_human_audio = on_human_audio
        self.on_human_event = on_human_event
        self.on_barge_in = on_barge_in
        self.auto_barge_in_on_vad = auto_barge_in_on_vad

        self._audio_pub_sid: int | None = None
        self._events_pub_sid: int | None = None
        self._active_tts_subgroup: SubgroupStream | None = None
        self._next_tts_group = 1
        self._next_event_group = 1
        self._subscribed_keys: set[str] = set()
        self._tasks: list[asyncio.Task[None]] = []
        self.barge_in_count = 0

    @property
    def is_speaking(self) -> bool:
        return self._active_tts_subgroup is not None and not self._active_tts_subgroup.closed

    async def start(self, *, subscribe_catalog: bool = True) -> None:
        header = json.dumps(
            {
                "schema": "com.lunacast.agent.timeline.v1",
                "room": self.room_id,
                "agent": self.agent_uid,
            },
            separators=(",", ":"),
        )
        self._audio_pub_sid = await self.client.publish_track(
            self.agent_ns, "audio", self.AUDIO_ALIAS, media_kind="audio"
        )
        self._events_pub_sid = await self.client.publish_track(
            self.agent_ns, "events", self.EVENTS_ALIAS, event_header=header
        )
        if subscribe_catalog:
            await self.client.subscribe_room_catalog(self.room_id)
            self._tasks.append(asyncio.create_task(self._catalog_watcher()))
        self._tasks.append(asyncio.create_task(self._audio_watcher()))
        self._tasks.append(asyncio.create_task(self._event_watcher()))

    async def subscribe_participant(
        self, uid: str, *, audio_track: str = "audio", events_track: str | None = None
    ) -> None:
        ns = f"room/{self.room_id}/{uid}"
        akey = f"{ns}/{audio_track}"
        if akey not in self._subscribed_keys:
            self._subscribed_keys.add(akey)
            await self.client.subscribe_track(ns, audio_track)
        if events_track:
            ekey = f"{ns}/{events_track}"
            if ekey not in self._subscribed_keys:
                self._subscribed_keys.add(ekey)
                await self.client.subscribe_event_timeline(ns, events_track)

    async def begin_tts_utterance(self, transcript: str = "") -> SubgroupStream:
        """Open a streaming TTS audio Subgroup (aborting any prior unfinished utterance first)."""
        if self.is_speaking:
            await self.barge_in(reason="new_utterance")
        gid = self._next_tts_group
        self._next_tts_group += 1
        sg = await self.client.open_subgroup(self.AUDIO_ALIAS, gid)
        self._active_tts_subgroup = sg
        if transcript:
            await self.emit_event(
                {"type": "agent_speaking", "group_id": gid, "text": transcript}
            )
        return sg

    async def barge_in(self, reason: str = "human_speech") -> bool:
        """Immediately interrupt active AI speech via QUIC `RESET_STREAM(CANCELLED)`."""
        sg = self._active_tts_subgroup
        if sg is None or sg.closed:
            return False
        self._active_tts_subgroup = None
        self.barge_in_count += 1
        await self.client.interrupt_stream(sg, code=RESET_CANCELLED)
        await self.emit_event(
            {"type": "agent_interrupted", "group_id": sg.group_id, "reason": reason}
        )
        if self.on_barge_in:
            res = self.on_barge_in(reason)
            if asyncio.iscoroutine(res):
                await res
        return True

    async def emit_event(self, data: dict[str, Any]) -> None:
        gid = self._next_event_group
        self._next_event_group += 1
        now_ms = int(time.time() * 1000)
        await self.client.publish_event_timeline(
            self.EVENTS_ALIAS,
            gid,
            0,
            [{"T": now_ms, "data": data}],
        )

    async def _catalog_watcher(self) -> None:
        while True:
            cat = await self.client.catalogs.get()
            if cat is None:
                break
            for tr in cat.tracks:
                ns = str(tr.get("namespace", ""))
                name = str(tr.get("name", ""))
                if not ns or not name or ns == self.agent_ns:
                    continue
                key = f"{ns}/{name}"
                if key in self._subscribed_keys:
                    continue
                packaging = str(tr.get("packaging", ""))
                role = str(tr.get("role", ""))
                if packaging == "eventtimeline":
                    self._subscribed_keys.add(key)
                    try:
                        await self.client.subscribe_event_timeline(ns, name)
                    except Exception:
                        self._subscribed_keys.discard(key)
                elif role == "audio" or "audio" in name or "mic" in name:
                    self._subscribed_keys.add(key)
                    try:
                        await self.client.subscribe_track(ns, name)
                    except Exception:
                        self._subscribed_keys.discard(key)

    async def _audio_watcher(self) -> None:
        while True:
            obj = await self.client.objects.get()
            if obj is None:
                break
            uid = obj.ns.split("/")[2] if obj.ns.startswith("room/") and obj.ns.count("/") >= 2 else obj.ns
            if self.auto_barge_in_on_vad and self.is_speaking and obj.voice_activity is True:
                await self.barge_in(reason=f"vad:{uid}")
            if self.on_human_audio:
                res = self.on_human_audio(uid, obj)
                if asyncio.iscoroutine(res):
                    await res

    async def _event_watcher(self) -> None:
        while True:
            ev = await self.client.event_timelines.get()
            if ev is None:
                break
            uid = ev.ns.split("/")[2] if ev.ns.startswith("room/") and ev.ns.count("/") >= 2 else ev.ns
            for rec in ev.records:
                d = rec.get("data")
                if isinstance(d, dict) and d.get("type") == "barge_in" and self.is_speaking:
                    await self.barge_in(reason=f"event:{uid}")
            if self.on_human_event:
                res = self.on_human_event(uid, ev)
                if asyncio.iscoroutine(res):
                    await res

    async def stop(self) -> None:
        if self.is_speaking:
            await self.barge_in(reason="session_stop")
        for t in self._tasks:
            t.cancel()
        for t in self._tasks:
            try:
                await t
            except BaseException:
                pass
        self._tasks.clear()
        if self._audio_pub_sid is not None:
            try:
                await self.client.unpublish_track(self._audio_pub_sid)
            except Exception:
                pass
        if self._events_pub_sid is not None:
            try:
                await self.client.unpublish_track(self._events_pub_sid)
            except Exception:
                pass
