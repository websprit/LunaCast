"""Asyncio Sidecar-Driven MOQT `draft-23` Client (`lunacast-cli agent-stdio`)."""

from __future__ import annotations

import asyncio
import json
import os
import pathlib
import struct
from contextlib import suppress
from dataclasses import dataclass
from typing import Any

RESET_CANCELLED = 0
MAX_FRAME_BYTES = 8 * 1024 * 1024


@dataclass(frozen=True)
class RxObject:
    ns: str
    track: str
    track_alias: int
    group_id: int
    subgroup_id: int
    object_id: int
    timestamp_us: int
    is_keyframe: bool
    payload: bytes
    audio_level_dbov: int | None = None
    voice_activity: bool | None = None


@dataclass(frozen=True)
class RxEventTimeline:
    ns: str
    track: str
    group_id: int
    object_id: int
    records: list[dict[str, Any]]


@dataclass(frozen=True)
class RxSubgroupReset:
    ns: str
    track: str
    track_alias: int
    group_id: int
    subgroup_id: int
    code: int


@dataclass(frozen=True)
class RxCatalog:
    ns: str
    track: str
    group_id: int
    object_id: int
    tracks: list[dict[str, Any]]


def _default_cli_binary() -> str:
    env_bin = os.environ.get("LUNACAST_CLI_BIN", "").strip()
    if env_bin:
        return env_bin
    repo_root = pathlib.Path(__file__).resolve().parents[3]
    for profile in ("release", "debug"):
        cand = repo_root / f"_build/native/{profile}/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe"
        if cand.is_file():
            return str(cand)
    return "lunacast-cli"


class SubgroupStream:
    """Streaming multi-object MOQT Subgroup handle supporting Barge-In `RESET_STREAM`."""

    def __init__(self, client: AsyncMoqtClient, stream_id: int, group_id: int) -> None:
        self._client = client
        self.stream_id = stream_id
        self.group_id = group_id
        self.next_object_id = 0
        self._object_lock = asyncio.Lock()
        self.closed = False

    async def write_object(
        self,
        payload: bytes,
        *,
        media_kind: str | None = None,
        timestamp_us: int = 0,
        is_keyframe: bool | None = None,
        audio_level_dbov: int | None = None,
        voice_activity: bool | None = None,
        fin: bool = False,
    ) -> None:
        # Commit an ID only after the sidecar accepts it. A queued write must
        # also observe a successful FIN from the preceding write.
        async with self._object_lock:
            if self.closed:
                raise RuntimeError("SubgroupStream is already closed or aborted")
            oid = self.next_object_id
            kf = (oid == 0) if is_keyframe is None else is_keyframe
            req: dict[str, Any] = {
                "op": "write_subgroup_object",
                "stream_id": self.stream_id,
                "group_id": self.group_id,
                "object_id": oid,
                "timestamp_us": timestamp_us,
                "is_keyframe": kf,
                "fin": fin,
            }
            if media_kind is not None:
                req["media_kind"] = media_kind
            if audio_level_dbov is not None:
                req["audio_level_dbov"] = int(audio_level_dbov)
            if voice_activity is not None:
                req["voice_activity"] = bool(voice_activity)
            await self._client._request(req, payload)
            self.next_object_id += 1
            if fin:
                self.closed = True

    async def finish(self) -> None:
        async with self._object_lock:
            if not self.closed:
                self.closed = True
                await self._client._request({"op": "finish_subgroup", "stream_id": self.stream_id})

    async def abort(self, code: int = RESET_CANCELLED) -> None:
        """Immediately emit QUIC `RESET_STREAM` (`CANCELLED = 0x0`) to stop downstream playback."""
        if not self.closed:
            self.closed = True
            await self._client._request(
                {"op": "abort_subgroup", "stream_id": self.stream_id, "code": code}
            )


class AsyncMoqtClient:
    """Process-isolated asyncio MOQT `draft-23` client powered by `lunacast-cli agent-stdio`."""

    def __init__(
        self,
        addr: str,
        *,
        sni: str = "",
        ca_cert: str = "",
        insecure_dev_cert: bool = False,
        token: str = "",
        token_env: str = "",
        token_file: str = "",
        sframe_room: str = "",
        sframe_passphrase: str = "",
        sframe_publisher: str = "agent",
        sframe_epoch: int = 0,
        cli_binary: str | None = None,
    ) -> None:
        self.addr = addr
        self.sni = sni
        self.ca_cert = ca_cert
        self.insecure_dev_cert = insecure_dev_cert
        self.token = token
        self.token_env = token_env
        self.token_file = token_file
        self.sframe_room = sframe_room
        self.sframe_passphrase = sframe_passphrase
        self.sframe_publisher = sframe_publisher
        self.sframe_epoch = sframe_epoch
        self.cli_binary = cli_binary or _default_cli_binary()

        self._proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._write_lock = asyncio.Lock()
        self._seq = 0
        self._pending_acks: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._ready_fut: asyncio.Future[dict[str, Any]] | None = None
        self.ready_info: dict[str, Any] = {}

        self.objects: asyncio.Queue[RxObject | None] = asyncio.Queue(maxsize=4096)
        self.event_timelines: asyncio.Queue[RxEventTimeline | None] = asyncio.Queue(maxsize=1024)
        self.subgroup_resets: asyncio.Queue[RxSubgroupReset | None] = asyncio.Queue(maxsize=1024)
        self.catalogs: asyncio.Queue[RxCatalog | None] = asyncio.Queue(maxsize=256)

    async def connect(self, timeout: float = 8.0) -> dict[str, Any]:
        args = [self.cli_binary, "agent-stdio", "--addr", self.addr]
        if self.sni:
            args.extend(["--sni", self.sni])
        if self.ca_cert:
            args.extend(["--ca-cert", self.ca_cert])
        if self.insecure_dev_cert:
            args.append("--insecure-dev-cert")

        env = dict(os.environ)
        if self.token_file:
            args.extend(["--token-file", self.token_file])
        elif self.token_env:
            args.extend(["--token-env", self.token_env])
        elif self.token:
            env["_LC_AGENT_JWT"] = self.token
            args.extend(["--token-env", "_LC_AGENT_JWT"])

        if self.sframe_room and self.sframe_passphrase:
            env["_LC_AGENT_SFRAME_PASS"] = self.sframe_passphrase
            args.extend(
                [
                    "--sframe-room",
                    self.sframe_room,
                    "--sframe-passphrase-env",
                    "_LC_AGENT_SFRAME_PASS",
                    "--sframe-publisher",
                    self.sframe_publisher,
                    "--sframe-epoch",
                    str(self.sframe_epoch),
                ]
            )

        loop = asyncio.get_running_loop()
        self._ready_fut = loop.create_future()
        self._proc = await asyncio.create_subprocess_exec(
            *args,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=env,
        )
        self._reader_task = asyncio.create_task(self._stdout_loop())
        try:
            self.ready_info = await asyncio.wait_for(self._ready_fut, timeout=timeout)
            return self.ready_info
        except Exception:
            stderr_txt = ""
            if self._proc and self._proc.stderr:
                try:
                    raw_err = await asyncio.wait_for(self._proc.stderr.read(), timeout=0.5)
                    stderr_txt = raw_err.decode("utf-8", errors="replace").strip()
                except Exception:
                    pass
            await self.close()
            raise ConnectionError(f"Failed connecting MOQT agent sidecar ({self.addr}): {stderr_txt}")

    async def __aenter__(self) -> AsyncMoqtClient:
        await self.connect()
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        await self.close()

    async def _stdout_loop(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        reader = self._proc.stdout
        try:
            while True:
                len_hdr = await reader.readexactly(4)
                (flen,) = struct.unpack(">I", len_hdr)
                if flen < 4 or flen > MAX_FRAME_BYTES:
                    break
                frame = await reader.readexactly(flen)
                (jlen,) = struct.unpack(">I", frame[:4])
                if jlen > flen - 4:
                    break
                meta = json.loads(frame[4 : 4 + jlen].decode("utf-8"))
                payload = frame[4 + jlen :]
                self._dispatch_event(meta, payload)
        except (asyncio.IncompleteReadError, asyncio.CancelledError):
            pass
        finally:
            if self._ready_fut and not self._ready_fut.done():
                self._ready_fut.set_exception(ConnectionError("agent-stdio exited before ready"))
            for fut in self._pending_acks.values():
                if not fut.done():
                    fut.set_exception(ConnectionError("agent-stdio closed"))
            self._pending_acks.clear()
            for q in (self.objects, self.event_timelines, self.subgroup_resets, self.catalogs):
                if q.full():
                    try:
                        q.get_nowait()
                    except asyncio.QueueEmpty:
                        pass
                try:
                    q.put_nowait(None)
                except asyncio.QueueFull:
                    pass

    def _dispatch_event(self, meta: dict[str, Any], payload: bytes) -> None:
        ev = meta.get("ev")
        if ev == "ready":
            if self._ready_fut and not self._ready_fut.done():
                self._ready_fut.set_result(meta)
        elif ev == "ack":
            seq = int(meta.get("seq", 0))
            fut = self._pending_acks.pop(seq, None)
            if fut and not fut.done():
                if meta.get("ok"):
                    fut.set_result(meta)
                else:
                    fut.set_exception(RuntimeError(meta.get("error", "agent-stdio command failed")))
        elif ev == "rx_object":
            item = RxObject(
                ns=str(meta.get("ns", "")),
                track=str(meta.get("track", "")),
                track_alias=int(meta.get("track_alias", 0)),
                group_id=int(meta.get("group_id", 0)),
                subgroup_id=int(meta.get("subgroup_id", 0)),
                object_id=int(meta.get("object_id", 0)),
                timestamp_us=int(meta.get("timestamp_us", 0)),
                is_keyframe=bool(meta.get("is_keyframe", False)),
                payload=payload,
                audio_level_dbov=(
                    int(meta["audio_level_dbov"]) if "audio_level_dbov" in meta else None
                ),
                voice_activity=(
                    bool(meta["voice_activity"]) if "voice_activity" in meta else None
                ),
            )
            if not self.objects.full():
                self.objects.put_nowait(item)
        elif ev == "rx_event_timeline":
            ev_item = RxEventTimeline(
                ns=str(meta.get("ns", "")),
                track=str(meta.get("track", "")),
                group_id=int(meta.get("group_id", 0)),
                object_id=int(meta.get("object_id", 0)),
                records=list(meta.get("records", [])),
            )
            if not self.event_timelines.full():
                self.event_timelines.put_nowait(ev_item)
        elif ev == "rx_subgroup_reset":
            rst = RxSubgroupReset(
                ns=str(meta.get("ns", "")),
                track=str(meta.get("track", "")),
                track_alias=int(meta.get("track_alias", 0)),
                group_id=int(meta.get("group_id", 0)),
                subgroup_id=int(meta.get("subgroup_id", 0)),
                code=int(meta.get("code", 0)),
            )
            if not self.subgroup_resets.full():
                self.subgroup_resets.put_nowait(rst)
        elif ev == "rx_catalog":
            cat = RxCatalog(
                ns=str(meta.get("ns", "")),
                track=str(meta.get("track", "")),
                group_id=int(meta.get("group_id", 0)),
                object_id=int(meta.get("object_id", 0)),
                tracks=list(meta.get("tracks", [])),
            )
            if not self.catalogs.full():
                self.catalogs.put_nowait(cat)

    async def _request(
        self, header: dict[str, Any], payload: bytes = b"", timeout: float = 5.0
    ) -> dict[str, Any]:
        if not self._proc or not self._proc.stdin:
            raise ConnectionError("AsyncMoqtClient is not connected")
        loop = asyncio.get_running_loop()
        async with self._write_lock:
            self._seq += 1
            seq = self._seq
            req = dict(header)
            req["seq"] = seq
            jbytes = json.dumps(req, separators=(",", ":")).encode("utf-8")
            flen = 4 + len(jbytes) + len(payload)
            fut: asyncio.Future[dict[str, Any]] = loop.create_future()
            self._pending_acks[seq] = fut
            frame = struct.pack(">II", flen, len(jbytes)) + jbytes + payload
            self._proc.stdin.write(frame)
            await self._proc.stdin.drain()
        try:
            return await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self._pending_acks.pop(seq, None)

    async def publish_track(
        self,
        ns: str,
        track: str,
        alias: int,
        *,
        event_header: str = "",
        media_kind: str | None = None,
    ) -> int:
        """Declare audio, video or data. Audio is live-only regardless of its name.

        Objects inherit the declaration. Without one, the first object sets
        the kind (default audio). Event timelines are always data.
        """
        if self.ready_info and self.ready_info.get("track_media_kind") is not True:
            raise RuntimeError("Update lunacast-cli before publishing. The sidecar lacks track media_kind support.")
        req: dict[str, Any] = {
            "op": "publish_track",
            "ns": ns,
            "track": track,
            "alias": alias,
            "event_header": event_header,
        }
        if media_kind is not None:
            req["media_kind"] = media_kind
        res = await self._request(req)
        return int(res.get("stream_id", 0))

    async def unpublish_track(self, stream_id: int) -> None:
        await self._request({"op": "unpublish_track", "stream_id": stream_id})

    async def subscribe_track(
        self,
        ns: str,
        track: str,
        *,
        rdv_ms: int = 5000,
        is_event_timeline: bool = False,
        is_catalog: bool = False,
    ) -> int:
        res = await self._request(
            {
                "op": "subscribe_track",
                "ns": ns,
                "track": track,
                "rdv_ms": rdv_ms,
                "is_event_timeline": is_event_timeline,
                "is_catalog": is_catalog,
            }
        )
        return int(res.get("stream_id", 0))

    async def subscribe_room_catalog(self, room_id: str, *, rdv_ms: int = 10000) -> int:
        return await self.subscribe_track(
            f"lunacast/v1/room/{room_id}", "catalog", rdv_ms=rdv_ms, is_catalog=True
        )

    async def subscribe_event_timeline(
        self, ns: str, track: str, *, rdv_ms: int = 5000
    ) -> int:
        return await self.subscribe_track(ns, track, rdv_ms=rdv_ms, is_event_timeline=True)

    async def unsubscribe_track(self, stream_id: int) -> None:
        await self._request({"op": "unsubscribe_track", "stream_id": stream_id})

    async def send_object(
        self,
        alias: int,
        group_id: int,
        object_id: int,
        payload: bytes,
        *,
        media_kind: str | None = None,
        timestamp_us: int = 0,
        is_keyframe: bool | None = None,
        audio_level_dbov: int | None = None,
        voice_activity: bool | None = None,
    ) -> None:
        kf = (object_id == 0) if is_keyframe is None else is_keyframe
        req: dict[str, Any] = {
            "op": "send_object",
            "alias": alias,
            "group_id": group_id,
            "object_id": object_id,
            "timestamp_us": timestamp_us,
            "is_keyframe": kf,
        }
        if media_kind is not None:
            req["media_kind"] = media_kind
        if audio_level_dbov is not None:
            req["audio_level_dbov"] = int(audio_level_dbov)
        if voice_activity is not None:
            req["voice_activity"] = bool(voice_activity)
        await self._request(req, payload)

    async def open_subgroup(
        self, alias: int, group_id: int, *, subgroup_id: int = 0, priority: int = 128
    ) -> SubgroupStream:
        res = await self._request(
            {
                "op": "open_subgroup",
                "alias": alias,
                "group_id": group_id,
                "subgroup_id": subgroup_id,
                "priority": priority,
            }
        )
        return SubgroupStream(self, int(res["stream_id"]), group_id)

    async def interrupt_stream(self, subgroup: SubgroupStream, code: int = RESET_CANCELLED) -> None:
        """Abort an in-flight Subgroup stream via QUIC `RESET_STREAM`."""
        await subgroup.abort(code=code)

    async def publish_event_timeline(
        self,
        alias: int,
        group_id: int,
        object_id: int,
        records: list[dict[str, Any]],
        *,
        gzip: bool = False,
    ) -> None:
        await self._request(
            {
                "op": "publish_event_timeline",
                "alias": alias,
                "group_id": group_id,
                "object_id": object_id,
                "gzip": gzip,
                "records": records,
            }
        )

    async def close(self) -> None:
        proc = self._proc
        self._proc = None
        timed_out = False
        if proc:
            if proc.stdin and not proc.stdin.is_closing():
                try:
                    jbytes = b'{"op":"close","seq":999999999}'
                    proc.stdin.write(struct.pack(">II", 4 + len(jbytes), len(jbytes)) + jbytes)
                    await asyncio.wait_for(proc.stdin.drain(), timeout=0.3)
                except Exception:
                    pass
                finally:
                    proc.stdin.close()
            try:
                await asyncio.wait_for(proc.wait(), timeout=1.0)
            except asyncio.TimeoutError:
                timed_out = True
                with suppress(ProcessLookupError):
                    proc.kill()
        if self._reader_task:
            self._reader_task.cancel()
            try:
                await self._reader_task
            except BaseException:
                pass
            self._reader_task = None
        if proc and timed_out:
            # Once the stdout reader has stopped, drain both pipes and reap
            # the killed sidecar before the caller can close its event loop.
            await proc.communicate()
