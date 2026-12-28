"""End-to-end verification suite for the LunaCast Python SDK (`ctypes` CoreFfi + asyncio Sidecar)."""

from __future__ import annotations

import asyncio
import os
import pathlib
import re
import subprocess
import sys
import time
import unittest
from contextlib import asynccontextmanager, suppress

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO_ROOT / "sdk" / "python"))

from lunacast import (  # noqa: E402
    AgentSession, AsyncMoqtClient, CoreFfi, RESET_CANCELLED, SubgroupStream,
)


class TestLunaCastPythonSdk(unittest.IsolatedAsyncioTestCase):
    def test_core_ffi_ctypes_primitives(self) -> None:
        ffi = CoreFfi()
        self.assertEqual(ffi.version, "lunacast-core/0.2.10")

        enc_v = ffi.encode_varint(15293)
        self.assertEqual(len(enc_v), 2)
        self.assertEqual(ffi.decode_varint(enc_v), (15293, 2))

        loc_raw = ffi.encode_loc_properties(
            48000,
            960000,
            include_video_marking=True,
            is_keyframe=True,
            temporal_id=1,
            spatial_lid=2,
            audio_level_byte=0x94,
        )
        meta = ffi.decode_loc_properties(loc_raw)
        self.assertEqual(meta.timescale, 48000)
        self.assertEqual(meta.timestamp, 960000)
        self.assertTrue(meta.is_independent)
        self.assertEqual(meta.temporal_id, 1)
        self.assertEqual(meta.spatial_layer_id, 2)
        self.assertEqual(meta.audio_level_dbov, 0x14)
        self.assertTrue(meta.voice_activity)

        packed = ffi.pack_private_0a(loc_raw, b"priv-opus-frame")
        unpacked_meta, unpacked_media = ffi.unpack_private_0a(packed)
        self.assertEqual(unpacked_media, b"priv-opus-frame")
        self.assertEqual(unpacked_meta.spatial_layer_id, 2)
        self.assertEqual(
            ffi.count_event_timeline_records('[{"T":1,"data":"a"},{"M":2,"data":"b"}]'), 2
        )

        # Cross-language moq-secure-objects golden vector check
        ct = ffi.secure_objects_seal_once(
            CoreFfi.SUITE_AES_128_GCM_SHA256_128,
            b"\x5a" * 32,
            b"\x01\x04room",
            b"video-hd",
            42,
            10,
            2,
            b"\x02\x2a",
            b"hello-secure-objects",
        )
        self.assertEqual(
            ct.hex(),
            "f55fda8d95b48d2ff6514cd8b1f61ef9f32abf3ccb9c93f3a0dfcbcacfe44b895d3f50e8",
        )
        pt = ffi.secure_objects_open_once(
            CoreFfi.SUITE_AES_128_GCM_SHA256_128,
            b"\x5a" * 32,
            b"\x01\x04room",
            b"video-hd",
            42,
            10,
            2,
            b"\x02\x2a",
            ct,
        )
        self.assertEqual(pt, b"hello-secure-objects")

    async def test_close_reaps_unresponsive_sidecar(self) -> None:
        client = AsyncMoqtClient("127.0.0.1:1")
        # Simulate a sidecar blocked on a full stderr pipe that ignores stdin.
        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-c",
            "import sys, time; sys.stderr.buffer.write(b'x' * 262144); time.sleep(60)",
            stdin=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        client._proc = proc
        try:
            await asyncio.wait_for(client.close(), timeout=3.0)
            self.assertIsNotNone(proc.returncode)
            self.assertNotEqual(proc.returncode, 0)
            assert proc.stderr is not None
            self.assertTrue(proc.stderr.at_eof())
        finally:
            if proc.returncode is None:
                with suppress(ProcessLookupError):
                    proc.kill()
                await proc.communicate()

    @asynccontextmanager
    async def _server(self, *args: str):
        srv_bin = REPO_ROOT / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
        self.assertTrue(srv_bin.is_file(), f"Missing server binary: {srv_bin}")

        env = dict(os.environ)
        env["LUNACAST_CLUSTER_SECRET"] = "0123456789abcdef0123456789abcdef"
        env["LUNACAST_CERT_SEED"] = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
        env["LUNACAST_ADMIN_TOKEN"] = "python-sdk-e2e-admin-token-012345"

        srv = await asyncio.create_subprocess_exec(
            str(srv_bin),
            "--listen=127.0.0.1:0",
            "--drain-grace-ms=250",  # Allow a graceful drain within the 2 s teardown timeout.
            "--allow-unauthenticated=true",
            "--allow-insecure-transport=true",
            "--admin-http=127.0.0.1:0",
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            env=env,
        )
        try:
            assert srv.stdout is not None
            listen_addr = ""
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                line = (await asyncio.wait_for(srv.stdout.readline(), timeout=5.0)).decode(
                    "utf-8", errors="replace"
                )
                m = re.search(r"listen=(127\.0\.0\.1:\d+)", line)
                if m:
                    listen_addr = m.group(1)
                    break
            self.assertTrue(listen_addr, "lunacast server failed to emit LUNACAST_READY")
            yield listen_addr
        finally:
            with suppress(ProcessLookupError):
                srv.terminate()
            try:
                await asyncio.wait_for(srv.communicate(), timeout=2.0)
            except asyncio.TimeoutError:
                with suppress(ProcessLookupError):
                    srv.kill()
                await srv.communicate()

    async def test_publishing_rejects_a_sidecar_without_track_kind_support(self) -> None:
        client = AsyncMoqtClient("127.0.0.1:1")
        client.ready_info = {"ev": "ready", "implementation": "lunacast/0.2.2"}
        with self.assertRaisesRegex(RuntimeError, "lunacast-cli"):
            await client.publish_track("room/demo/alice", "speech", 1, media_kind="audio")

    async def test_concurrent_subgroup_writes_serialize_acknowledged_ids(self) -> None:
        client = AsyncMoqtClient("127.0.0.1:1")
        seen = []

        async def acknowledge(req, payload):
            seen.append(req["object_id"])
            await asyncio.sleep(0)
            if payload == b"bad":
                raise RuntimeError("conflicting media_kind")

        client._request = acknowledge
        sg = SubgroupStream(client, 2, 1)
        results = await asyncio.gather(
            sg.write_object(b"bad"),
            sg.write_object(b"one"),
            sg.write_object(b"two", fin=True),
            sg.write_object(b"after-fin"),
            return_exceptions=True,
        )
        self.assertIsInstance(results[0], RuntimeError)
        self.assertEqual(results[1:3], [None, None])
        self.assertIsInstance(results[3], RuntimeError)
        self.assertEqual(seen, [0, 0, 1])
        self.assertEqual(sg.next_object_id, 2)

    async def _check_audio_cache(self, workers: int) -> None:
        async with self._server(
            "--server-mode=relay", "--dispatch=pure", f"--workers={workers}"
        ) as addr, AsyncMoqtClient(
            addr, insecure_dev_cert=True
        ) as publisher, AsyncMoqtClient(addr, insecure_dev_cert=True) as listener:
            # Old clients first specify the kind on an object. Use the same
            # track name for data so a name-based workaround cannot pass.
            for alias, (declared, kind, subgroup) in enumerate((
                (None, "audio", False),
                (None, "audio", True),
                ("audio", "audio", False),
                ("audio", "audio", True),
                ("data", "data", False),
                (None, "data", True),
            ), 1):
                ns = f"room/voice/p{alias}"
                payload = f"sample-{alias}".encode()
                kwargs = {"media_kind": declared} if declared else {}
                await publisher.publish_track(ns, "speech", alias, **kwargs)
                await listener.subscribe_track(ns, "speech")
                # Wait for the SUBSCRIBE round trip before publishing a live-only object.
                await asyncio.sleep(0.18)
                if declared == "audio":
                    with self.assertRaisesRegex(RuntimeError, "media_kind"):
                        await publisher.publish_event_timeline(alias, 1, 0, [{"T": 1, "data": "bad"}])
                params = {} if declared else {"media_kind": kind}
                if subgroup:
                    sg = await publisher.open_subgroup(alias, 1)
                    if declared:
                        with self.assertRaisesRegex(RuntimeError, "media_kind"):
                            await sg.write_object(b"wrong", media_kind="video", fin=True)
                        self.assertFalse(sg.closed)
                        self.assertEqual(sg.next_object_id, 0)
                    await sg.write_object(payload, fin=True, **params)
                else:
                    if declared:
                        with self.assertRaisesRegex(RuntimeError, "media_kind"):
                            await publisher.send_object(alias, 1, 0, b"wrong", media_kind="video")
                    await publisher.send_object(alias, 1, 0, payload, **params)
                obj = await asyncio.wait_for(listener.objects.get(), timeout=4.0)
                self.assertIsNotNone(obj)
                self.assertEqual((obj.ns, obj.track, obj.object_id, obj.payload), (ns, "speech", 0, payload))
                for _ in range(workers):
                    fetch = await asyncio.create_subprocess_exec(
                        publisher.cli_binary, "fetch", "--insecure-dev-cert", "--addr", addr,
                        "--ns", ns, "--track", "speech", "--framing", "raw",
                        "--start-group", "1", "--end-group", "1", "--timeout-ms", "2500",
                        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                    )
                    out, err = await asyncio.wait_for(fetch.communicate(), timeout=5.0)
                    if kind == "audio":
                        self.assertEqual(out, b"")
                        self.assertNotEqual(fetch.returncode, 0)
                        self.assertIn(b"FETCH rejected with MOQT error code 3\n", err)
                    else:
                        self.assertEqual(fetch.returncode, 0, err)
                        self.assertEqual(out, payload)
            with self.assertRaisesRegex(RuntimeError, "media_kind"):
                await publisher.publish_track("room/voice/test", "speech", 90, media_kind="typo")
            with self.assertRaisesRegex(RuntimeError, "media_kind"):
                await publisher.publish_track(
                    "room/voice/test", "events", 91, media_kind="audio", event_header="{}"
                )

    async def test_custom_audio_is_live_only(self) -> None:
        await self._check_audio_cache(1)

    async def test_custom_audio_is_live_only_across_workers(self) -> None:
        await self._check_audio_cache(4)

    async def test_async_agent_session_and_barge_in_reset(self) -> None:
        async with self._server("--auto-room-catalog=true") as listen_addr:
            async with AsyncMoqtClient(
                listen_addr, insecure_dev_cert=True
            ) as agent_cli, AsyncMoqtClient(
                listen_addr, insecure_dev_cert=True
            ) as human_cli:
                barge_reasons: asyncio.Queue[str] = asyncio.Queue()

                async def check_interruption(group_id: int, reason: str) -> None:
                    # The peer can receive RESET_STREAM while the agent is still
                    # publishing its timeline event, before on_barge_in runs.
                    callback = await asyncio.wait_for(barge_reasons.get(), timeout=3.0)
                    self.assertEqual(callback, reason)
                    event = await asyncio.wait_for(human_cli.event_timelines.get(), timeout=3.0)
                    assert event is not None
                    data = event.records[0]["data"]
                    self.assertEqual(data["type"], "agent_interrupted")
                    self.assertEqual(data["group_id"], group_id)
                    self.assertEqual(data["reason"], reason)
                    self.assertTrue(barge_reasons.empty())

                agent = AgentSession(
                    agent_cli,
                    "voice-demo",
                    "bot",
                    on_barge_in=barge_reasons.put_nowait,
                )
                await agent.start(subscribe_catalog=False)

                # Human subscribes to AI bot's audio & eventtimeline tracks and publishes own mic+events.
                await human_cli.subscribe_track("room/voice-demo/bot", "audio")
                await human_cli.subscribe_event_timeline("room/voice-demo/bot", "events")
                await human_cli.publish_track("room/voice-demo/alice", "audio", 1)
                await human_cli.publish_track(
                    "room/voice-demo/alice",
                    "events",
                    2,
                    event_header='{"role":"human"}',
                )
                await agent.subscribe_participant("alice", audio_track="audio", events_track="events")
                await asyncio.sleep(0.05)

                # 1. AI Bot begins streaming a multi-chunk TTS utterance on Group 1.
                sg = await agent.begin_tts_utterance("Hello Alice, let me explain...")
                await sg.write_object(b"opus-tts-frame-0", timestamp_us=20_000)
                await sg.write_object(b"opus-tts-frame-1", timestamp_us=40_000)

                rx0 = await asyncio.wait_for(human_cli.objects.get(), timeout=3.0)
                rx1 = await asyncio.wait_for(human_cli.objects.get(), timeout=3.0)
                assert rx0 is not None and rx1 is not None
                self.assertEqual(rx0.payload, b"opus-tts-frame-0")
                self.assertEqual(rx1.payload, b"opus-tts-frame-1")

                ev_speak = await asyncio.wait_for(human_cli.event_timelines.get(), timeout=3.0)
                assert ev_speak is not None
                self.assertEqual(ev_speak.records[0]["data"]["type"], "agent_speaking")
                self.assertEqual(ev_speak.records[0]["data"]["group_id"], 1)

                # 2. Human sends a `barge_in` event -> Agent aborts open Subgroup via RESET_STREAM(CANCELLED=0)!
                t0 = time.perf_counter()
                await human_cli.publish_event_timeline(
                    2, 1, 0, [{"T": int(time.time() * 1000), "data": {"type": "barge_in"}}]
                )
                rst = await asyncio.wait_for(human_cli.subgroup_resets.get(), timeout=3.0)
                elapsed_ms = (time.perf_counter() - t0) * 1000.0
                assert rst is not None
                self.assertEqual(rst.ns, "room/voice-demo/bot")
                self.assertEqual(rst.track, "audio")
                self.assertEqual(rst.group_id, 1)
                self.assertEqual(rst.code, RESET_CANCELLED)
                self.assertEqual(agent.barge_in_count, 1)
                # Keep the integration timeout separate from the 20 ms performance target.
                self.assertLess(elapsed_ms, 150.0)
                await check_interruption(1, "event:alice")

                # 3. RFC 6464 Audio VAD auto-barge-in (`voice_activity=True` triggers RESET_STREAM!)
                sg2 = await agent.begin_tts_utterance("Second turn before human speaks...")
                await sg2.write_object(b"opus-tts-turn2-0", timestamp_us=60_000)
                rx_t2 = await asyncio.wait_for(human_cli.objects.get(), timeout=3.0)
                assert rx_t2 is not None and rx_t2.payload == b"opus-tts-turn2-0"
                ev_sp2 = await asyncio.wait_for(human_cli.event_timelines.get(), timeout=3.0)
                assert ev_sp2 is not None
                self.assertEqual(ev_sp2.records[0]["data"]["type"], "agent_speaking")
                self.assertEqual(ev_sp2.records[0]["data"]["group_id"], 2)

                await human_cli.send_object(
                    1,
                    10,
                    0,
                    b"human-speech-opus",
                    media_kind="audio",
                    timestamp_us=80_000,
                    audio_level_dbov=18,
                    voice_activity=True,
                )
                rst2 = await asyncio.wait_for(human_cli.subgroup_resets.get(), timeout=3.0)
                assert rst2 is not None
                self.assertEqual(rst2.ns, "room/voice-demo/bot")
                self.assertEqual(rst2.track, "audio")
                self.assertEqual(rst2.group_id, 2)
                self.assertEqual(rst2.code, RESET_CANCELLED)
                self.assertEqual(agent.barge_in_count, 2)
                await check_interruption(2, "vad:alice")

                await agent.stop()


if __name__ == "__main__":
    unittest.main()
