"""Pure stdlib ctypes binding to `liblunacast_core.{dylib,so}` (`ffi/`)."""

from __future__ import annotations

import ctypes
import os
import pathlib
import sys
from dataclasses import dataclass


class _LcLocMeta(ctypes.Structure):
    _fields_ = [
        ("timescale", ctypes.c_uint64),
        ("timestamp", ctypes.c_uint64),
        ("has_timescale", ctypes.c_int32),
        ("has_timestamp", ctypes.c_int32),
        ("has_video_marking", ctypes.c_int32),
        ("is_independent", ctypes.c_int32),
        ("is_discardable", ctypes.c_int32),
        ("base_layer_sync", ctypes.c_int32),
        ("temporal_id", ctypes.c_uint8),
        ("spatial_layer_id", ctypes.c_int32),
        ("audio_level_dbov", ctypes.c_int32),
        ("voice_activity", ctypes.c_int32),
    ]


@dataclass(frozen=True)
class LocMeta:
    timescale: int
    timestamp: int
    is_independent: bool
    temporal_id: int
    spatial_layer_id: int | None
    audio_level_dbov: int | None
    voice_activity: bool


def _default_lib_path() -> pathlib.Path:
    env_p = os.environ.get("LUNACAST_CORE_LIB", "").strip()
    if env_p:
        return pathlib.Path(env_p)
    ext = ".dylib" if sys.platform == "darwin" else (".dll" if os.name == "nt" else ".so")
    repo_root = pathlib.Path(__file__).resolve().parents[3]
    return repo_root / "_build" / "ffi" / f"liblunacast_core{ext}"


class CoreFfi:
    """Thread-safe synchronous Sans-I/O codec & E2EE primitives via `liblunacast_core`."""

    SUITE_AES_128_CTR_HMAC_SHA256_80 = 0x0001
    SUITE_AES_128_GCM_SHA256_128 = 0x0004
    SUITE_AES_256_GCM_SHA512_128 = 0x0005

    def __init__(self, lib_path: str | os.PathLike[str] | None = None) -> None:
        path = pathlib.Path(lib_path) if lib_path else _default_lib_path()
        self._lib = ctypes.CDLL(str(path))
        self._bind_signatures()
        self._lib.lc_core_init()

    def _bind_signatures(self) -> None:
        lib = self._lib
        lib.lc_core_init.argtypes = []
        lib.lc_core_init.restype = None

        lib.lc_version.argtypes = []
        lib.lc_version.restype = ctypes.c_char_p

        lib.lc_varint_encode.argtypes = [ctypes.c_uint64, ctypes.c_char_p, ctypes.c_size_t]
        lib.lc_varint_encode.restype = ctypes.c_int32

        lib.lc_varint_decode.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.POINTER(ctypes.c_uint64),
            ctypes.POINTER(ctypes.c_size_t),
        ]
        lib.lc_varint_decode.restype = ctypes.c_int32

        lib.lc_loc_encode_properties.argtypes = [
            ctypes.c_uint64,
            ctypes.c_uint64,
            ctypes.c_int32,
            ctypes.c_int32,
            ctypes.c_uint8,
            ctypes.c_int32,
            ctypes.c_int32,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_loc_encode_properties.restype = ctypes.c_int32

        lib.lc_loc_decode_properties.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.POINTER(_LcLocMeta),
        ]
        lib.lc_loc_decode_properties.restype = ctypes.c_int32

        lib.lc_msf_validate_catalog.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_int32,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_msf_validate_catalog.restype = ctypes.c_int32

        lib.lc_loc_pack_private_0a.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_loc_pack_private_0a.restype = ctypes.c_int32

        lib.lc_loc_unpack_private_0a.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.POINTER(_LcLocMeta),
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_loc_unpack_private_0a.restype = ctypes.c_int32

        lib.lc_msf_count_event_timeline_records.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_msf_count_event_timeline_records.restype = ctypes.c_int32

        lib.lc_secure_objects_create.argtypes = [
            ctypes.c_uint16,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_uint64,
        ]
        lib.lc_secure_objects_create.restype = ctypes.c_int32

        lib.lc_secure_objects_seal.argtypes = [
            ctypes.c_int32,
            ctypes.c_uint64,
            ctypes.c_uint64,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_secure_objects_seal.restype = ctypes.c_int32

        lib.lc_secure_objects_open.argtypes = [
            ctypes.c_int32,
            ctypes.c_uint64,
            ctypes.c_uint64,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_char_p,
            ctypes.c_size_t,
        ]
        lib.lc_secure_objects_open.restype = ctypes.c_int32

        lib.lc_secure_objects_free.argtypes = [ctypes.c_int32]
        lib.lc_secure_objects_free.restype = ctypes.c_int32

    @property
    def version(self) -> str:
        raw = self._lib.lc_version()
        return raw.decode("utf-8") if raw else ""

    def encode_varint(self, val: int) -> bytes:
        buf = ctypes.create_string_buffer(8)
        n = self._lib.lc_varint_encode(val, buf, 8)
        if n < 0:
            raise ValueError(f"lc_varint_encode failed: {n}")
        return buf.raw[:n]

    def decode_varint(self, data: bytes) -> tuple[int, int]:
        v = ctypes.c_uint64(0)
        used = ctypes.c_size_t(0)
        rc = self._lib.lc_varint_decode(data, len(data), ctypes.byref(v), ctypes.byref(used))
        if rc != 0:
            raise ValueError(f"lc_varint_decode failed: {rc}")
        return int(v.value), int(used.value)

    def encode_loc_properties(
        self,
        timescale: int,
        timestamp: int,
        *,
        include_video_marking: bool = True,
        is_keyframe: bool = False,
        temporal_id: int = 0,
        spatial_lid: int = -1,
        audio_level_byte: int = -1,
    ) -> bytes:
        buf = ctypes.create_string_buffer(64)
        n = self._lib.lc_loc_encode_properties(
            timescale,
            timestamp,
            1 if include_video_marking else 0,
            1 if is_keyframe else 0,
            temporal_id & 0x07,
            spatial_lid,
            audio_level_byte,
            buf,
            64,
        )
        if n < 0:
            raise ValueError(f"lc_loc_encode_properties failed: {n}")
        return buf.raw[:n]

    def decode_loc_properties(self, raw: bytes) -> LocMeta:
        m = _LcLocMeta()
        rc = self._lib.lc_loc_decode_properties(raw, len(raw), ctypes.byref(m))
        if rc != 0:
            raise ValueError(f"lc_loc_decode_properties failed: {rc}")
        return LocMeta(
            timescale=int(m.timescale),
            timestamp=int(m.timestamp),
            is_independent=bool(m.is_independent),
            temporal_id=int(m.temporal_id),
            spatial_layer_id=None if m.spatial_layer_id < 0 else int(m.spatial_layer_id),
            audio_level_dbov=None if m.audio_level_dbov < 0 else int(m.audio_level_dbov),
            voice_activity=bool(m.voice_activity),
        )

    def validate_msf_catalog(self, catalog_json: str, *, allow_inline_track_base_key: bool = False) -> None:
        raw = catalog_json.encode("utf-8")
        err = ctypes.create_string_buffer(256)
        rc = self._lib.lc_msf_validate_catalog(
            raw, len(raw), 1 if allow_inline_track_base_key else 0, err, 256
        )
        if rc != 0:
            raise ValueError(err.value.decode("utf-8", errors="replace") or f"MSF validation error {rc}")

    def count_event_timeline_records(self, timeline_json: str) -> int:
        raw = timeline_json.encode("utf-8")
        n = self._lib.lc_msf_count_event_timeline_records(raw, len(raw))
        if n < 0:
            raise ValueError(f"lc_msf_count_event_timeline_records failed: {n}")
        return int(n)

    def pack_private_0a(self, priv_kvps: bytes, media_payload: bytes) -> bytes:
        cap = len(priv_kvps) + len(media_payload) + 16
        out = ctypes.create_string_buffer(cap)
        n = self._lib.lc_loc_pack_private_0a(
            priv_kvps, len(priv_kvps), media_payload, len(media_payload), out, cap
        )
        if n < 0:
            raise ValueError(f"lc_loc_pack_private_0a failed: {n}")
        return out.raw[:n]

    def unpack_private_0a(self, plaintext: bytes) -> tuple[LocMeta, bytes]:
        m = _LcLocMeta()
        out = ctypes.create_string_buffer(len(plaintext) + 1)
        n = self._lib.lc_loc_unpack_private_0a(
            plaintext, len(plaintext), ctypes.byref(m), out, len(out)
        )
        if n < 0:
            raise ValueError(f"lc_loc_unpack_private_0a failed: {n}")
        meta = LocMeta(
            timescale=int(m.timescale),
            timestamp=int(m.timestamp),
            is_independent=bool(m.is_independent),
            temporal_id=int(m.temporal_id),
            spatial_layer_id=None if m.spatial_layer_id < 0 else int(m.spatial_layer_id),
            audio_level_dbov=None if m.audio_level_dbov < 0 else int(m.audio_level_dbov),
            voice_activity=bool(m.voice_activity),
        )
        return meta, out.raw[:n]

    def secure_objects_seal_once(
        self,
        suite_id: int,
        track_base_key: bytes,
        track_ns_wire: bytes,
        track_name: bytes,
        kid: int,
        group_id: int,
        object_id: int,
        immutable_props: bytes,
        plaintext: bytes,
    ) -> bytes:
        h = self._lib.lc_secure_objects_create(
            suite_id,
            track_base_key,
            len(track_base_key),
            track_ns_wire,
            len(track_ns_wire),
            track_name,
            len(track_name),
            kid,
        )
        if h <= 0:
            raise ValueError(f"lc_secure_objects_create failed: {h}")
        try:
            out = ctypes.create_string_buffer(len(plaintext) + 64)
            n = self._lib.lc_secure_objects_seal(
                h,
                group_id,
                object_id,
                immutable_props,
                len(immutable_props),
                plaintext,
                len(plaintext),
                out,
                len(out),
            )
            if n < 0:
                raise ValueError(f"lc_secure_objects_seal failed: {n}")
            return out.raw[:n]
        finally:
            self._lib.lc_secure_objects_free(h)

    def secure_objects_open_once(
        self,
        suite_id: int,
        track_base_key: bytes,
        track_ns_wire: bytes,
        track_name: bytes,
        kid: int,
        group_id: int,
        object_id: int,
        immutable_props: bytes,
        ciphertext: bytes,
    ) -> bytes:
        h = self._lib.lc_secure_objects_create(
            suite_id,
            track_base_key,
            len(track_base_key),
            track_ns_wire,
            len(track_ns_wire),
            track_name,
            len(track_name),
            kid,
        )
        if h <= 0:
            raise ValueError(f"lc_secure_objects_create failed: {h}")
        try:
            out = ctypes.create_string_buffer(len(ciphertext) + 16)
            n = self._lib.lc_secure_objects_open(
                h,
                group_id,
                object_id,
                immutable_props,
                len(immutable_props),
                ciphertext,
                len(ciphertext),
                out,
                len(out),
            )
            if n < 0:
                raise ValueError(f"lc_secure_objects_open failed: {n}")
            return out.raw[:n]
        finally:
            self._lib.lc_secure_objects_free(h)
