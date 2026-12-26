#!/usr/bin/env python3
"""LunaCast Realtime Voice & Multimodal AI Agent (`examples/ai_agent_echo.py`).

Modes:
1. Live Room Agent:
     python3 examples/ai_agent_echo.py --addr 127.0.0.1:4433 --room demo --insecure-dev-cert
   Joins `room/<room>/<agent_uid>`, watches `lunacast/v1/room/<room>/catalog`, subscribes to
   human audio & `eventtimeline` tracks, streams 20ms 48kHz synthetic/TTS audio chunks + MSF
   `eventtimeline` transcripts, and aborts active speech via QUIC `RESET_STREAM(0x0)`
   whenever human barge-in occurs.
2. Self-Contained End-to-End Smoke Verification (`--smoke-check`):
     python3 examples/ai_agent_echo.py --smoke-check
   Spins up an ephemeral `lunacast` SFU + local HMAC-verified `agent.dispatch` webhook receiver,
   verifies automatic AI Agent dispatch when `alice` joins, verifies bidirectional audio +
   `eventtimeline` captions + Barge-In `RESET_STREAM(CANCELLED)`, and exits 0.
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import hmac
import json
import math
import os
import pathlib
import re
import struct
import sys
import time
from contextlib import suppress
from typing import Any

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "sdk" / "python"))

from lunacast import AgentSession, AsyncMoqtClient, RESET_CANCELLED, RxEventTimeline, RxObject  # noqa: E402


def synthesize_48khz_tone_frame(frame_idx: int, freq_hz: float = 440.0) -> bytes:
    """Generate one 20ms 48kHz 16-bit PCM mono frame (960 samples = 1920 bytes).
    Replace this hook with Opus / Kokoro / Edge-TTS / OpenAI Realtime audio chunks in production.
    """
    samples = 960
    base_t = frame_idx * samples
    buf = bytearray(samples * 2)
    for i in range(samples):
        val = int(12000.0 * math.sin(2.0 * math.pi * freq_hz * ((base_t + i) / 48000.0)))
        struct.pack_into("<h", buf, i * 2, val)
    return bytes(buf)


class EchoVoiceAgent:
    """Pluggable Voice Agent responding to human prompts and supporting Barge-In."""

    def __init__(self, session: AgentSession, *, utterance_frames: int = 20) -> None:
        self.session = session
        self.utterance_frames = utterance_frames
        self._speak_task: asyncio.Task[None] | None = None

    async def handle_prompt(self, uid: str, text: str) -> None:
        reply = f"Echo to {uid}: {text}"
        sg = await self.session.begin_tts_utterance(transcript=reply)

        async def _stream_tts() -> None:
            try:
                for idx in range(self.utterance_frames):
                    if sg.closed:
                        return
                    pcm = synthesize_48khz_tone_frame(idx)
                    is_last = idx + 1 == self.utterance_frames
                    await sg.write_object(
                        pcm,
                        media_kind="audio",
                        timestamp_us=(idx + 1) * 20_000,
                        fin=is_last,
                    )
                    if not is_last:
                        await asyncio.sleep(0.015)
            except Exception:
                pass

        self._speak_task = asyncio.create_task(_stream_tts())


async def run_live_agent(args: argparse.Namespace) -> None:
    async with AsyncMoqtClient(
        args.addr,
        sni=args.sni,
        ca_cert=args.ca_cert,
        insecure_dev_cert=args.insecure_dev_cert,
        token_env=args.token_env,
        token_file=args.token_file,
    ) as cli:
        agent_logic: EchoVoiceAgent | None = None

        async def on_event(uid: str, ev: RxEventTimeline) -> None:
            if not agent_logic:
                return
            for rec in ev.records:
                d = rec.get("data")
                if isinstance(d, dict) and d.get("type") == "user_prompt":
                    await agent_logic.handle_prompt(uid, str(d.get("text", "hello")))

        sess = AgentSession(
            cli,
            args.room,
            args.agent_uid,
            on_human_event=on_event,
            on_barge_in=lambda r: print(f"[agent] BARGE-IN interrupted active TTS ({r})", flush=True),
        )
        agent_logic = EchoVoiceAgent(sess)
        await sess.start(subscribe_catalog=True)
        print(
            f"[agent] Joined room='{args.room}' as '{args.agent_uid}' on {args.addr}; awaiting participants...",
            flush=True,
        )
        stop_ev = asyncio.Event()
        try:
            await stop_ev.wait()
        except asyncio.CancelledError:
            pass
        finally:
            await sess.stop()


async def run_smoke_check() -> None:
    srv_bin = REPO_ROOT / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
    if not srv_bin.is_file():
        raise FileNotFoundError(f"Missing release server binary: {srv_bin}")

    webhook_secret_hex = "aa" * 32
    webhook_secret_bytes = bytes.fromhex(webhook_secret_hex)
    dispatch_events: asyncio.Queue[dict[str, Any]] = asyncio.Queue()

    async def handle_webhook_conn(
        reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=3.0)
            hdr_text = head.decode("latin1")
            clen = 0
            sig_hdr = ""
            for line in hdr_text.split("\r\n")[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    kl = k.strip().lower()
                    if kl == "content-length":
                        clen = int(v.strip())
                    elif kl == "x-lunacast-signature":
                        sig_hdr = v.strip()
            body = await asyncio.wait_for(reader.readexactly(clen), timeout=3.0)
            expected_sig = hmac.new(webhook_secret_bytes, body, hashlib.sha256).hexdigest()
            if sig_hdr.endswith(expected_sig):
                payload = json.loads(body.decode("utf-8"))
                if payload.get("event") == "agent.dispatch" or payload.get("event_type") == "agent.dispatch":
                    await dispatch_events.put(payload)
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
            await writer.drain()
        except Exception:
            pass
        finally:
            writer.close()

    wh_srv = await asyncio.start_server(handle_webhook_conn, "127.0.0.1", 0)
    wh_port = wh_srv.sockets[0].getsockname()[1]
    wh_url = f"http://127.0.0.1:{wh_port}/agent-dispatch"

    env = dict(os.environ)
    env["LUNACAST_CLUSTER_SECRET"] = "0123456789abcdef0123456789abcdef"
    env["LUNACAST_CERT_SEED"] = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
    env["LUNACAST_ADMIN_TOKEN"] = "voice-agent-demo-admin-token-2026"
    env["LUNACAST_WEBHOOK_SECRET_HEX"] = webhook_secret_hex

    srv = await asyncio.create_subprocess_exec(
        str(srv_bin),
        "--listen=127.0.0.1:0",
        "--drain-grace-ms=250",  # Allow a graceful drain within the 2 s teardown timeout.
        "--allow-unauthenticated=true",
        "--allow-insecure-transport=true",
        "--allow-private-webhooks=true",
        "--auto-room-catalog=true",
        f"--agent-dispatch-webhook={wh_url}",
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
        if not listen_addr:
            raise RuntimeError("lunacast server did not report listen address")

        async with AsyncMoqtClient(listen_addr, insecure_dev_cert=True) as human_cli:
            # 1. Alice publishes her microphone & eventtimeline track -> triggers auto `agent.dispatch` Webhook!
            await human_cli.publish_track("room/standup/alice", "audio", 1, media_kind="audio")
            await human_cli.publish_track(
                "room/standup/alice", "events", 2, event_header='{"role":"human"}'
            )
            dispatch_ev = await asyncio.wait_for(dispatch_events.get(), timeout=4.0)
            room_id = str(dispatch_ev.get("room_id", ""))
            assert room_id == "standup", f"unexpected dispatch room_id: {dispatch_ev}"
            print(f"[1/3] Verified HMAC-signed agent.dispatch webhook for room='{room_id}'")

            # 2. Dispatcher spawns AI Agent into `standup`; Agent auto-discovers Alice via room MSF Catalog!
            async with AsyncMoqtClient(listen_addr, insecure_dev_cert=True) as agent_cli:
                barge_log: list[str] = []
                echo_holder: list[EchoVoiceAgent] = []

                async def on_human_ev(uid: str, ev: RxEventTimeline) -> None:
                    for rec in ev.records:
                        d = rec.get("data")
                        if isinstance(d, dict) and d.get("type") == "user_prompt":
                            await echo_holder[0].handle_prompt(uid, str(d.get("text", "")))

                sess = AgentSession(
                    agent_cli,
                    room_id,
                    "ai-bot",
                    on_human_event=on_human_ev,
                    on_barge_in=lambda r: barge_log.append(r),
                )
                echo_holder.append(EchoVoiceAgent(sess, utterance_frames=30))
                await sess.start(subscribe_catalog=True)

                # Human subscribes to AI Agent's audio & eventtimeline tracks.
                await human_cli.subscribe_track("room/standup/ai-bot", "audio")
                await human_cli.subscribe_event_timeline("room/standup/ai-bot", "events")
                await asyncio.sleep(0.15)

                # Human sends a prompt event -> AI starts streaming 30 frames of 48kHz audio + caption!
                await human_cli.publish_event_timeline(
                    2,
                    1,
                    0,
                    [{"T": int(time.time() * 1000), "data": {"type": "user_prompt", "text": "Summarize Q4"}}],
                )
                first_audio = await asyncio.wait_for(human_cli.objects.get(), timeout=4.0)
                first_caption = await asyncio.wait_for(human_cli.event_timelines.get(), timeout=4.0)
                assert first_audio is not None and len(first_audio.payload) == 1920
                assert first_caption is not None
                assert "Summarize Q4" in first_caption.records[0]["data"]["text"]
                print("[2/3] Verified AI Agent streaming 48kHz audio + MSF eventtimeline transcript")

                # 3. Mid-sentence Human Barge-In -> verify QUIC RESET_STREAM(CANCELLED=0x0)!
                t_barge = time.perf_counter()
                await human_cli.publish_event_timeline(
                    2, 2, 0, [{"T": int(time.time() * 1000), "data": {"type": "barge_in"}}]
                )
                rst = await asyncio.wait_for(human_cli.subgroup_resets.get(), timeout=3.0)
                barge_ms = (time.perf_counter() - t_barge) * 1000.0
                assert rst is not None and rst.code == RESET_CANCELLED
                assert sess.barge_in_count == 1
                print(
                    f"[3/3] Verified Barge-In QUIC RESET_STREAM(CANCELLED=0x0) round-trip in {barge_ms:.2f} ms"
                )
                await sess.stop()
    finally:
        wh_srv.close()
        await wh_srv.wait_closed()
        with suppress(ProcessLookupError):
            srv.terminate()
        try:
            await asyncio.wait_for(srv.communicate(), timeout=2.0)
        except asyncio.TimeoutError:
            with suppress(ProcessLookupError):
                srv.kill()
            await srv.communicate()
    print("AI_VOICE_AGENT_DEMO_OK")


def main() -> None:
    ap = argparse.ArgumentParser(description="LunaCast MOQT Realtime AI Voice Agent")
    ap.add_argument("--smoke-check", action="store_true", help="Run self-contained E2E verification")
    ap.add_argument("--addr", default="127.0.0.1:4433", help="LunaCast QUIC UDP endpoint")
    ap.add_argument("--sni", default="", help="TLS SNI hostname")
    ap.add_argument("--ca-cert", default="", help="Trusted CA/leaf PEM file")
    ap.add_argument("--insecure-dev-cert", action="store_true", help="Loopback dev cert skip")
    ap.add_argument("--room", default="demo", help="Room ID")
    ap.add_argument("--agent-uid", default="ai-agent", help="Agent participant UID")
    ap.add_argument("--token-env", default="", help="Environment variable holding Agent JWT")
    ap.add_argument("--token-file", default="", help="File holding Agent JWT")
    args = ap.parse_args()

    if args.smoke_check:
        asyncio.run(run_smoke_check())
    else:
        asyncio.run(run_live_agent(args))


if __name__ == "__main__":
    main()
