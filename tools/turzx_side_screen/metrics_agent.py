from __future__ import annotations

import argparse
import asyncio
from collections.abc import Mapping
from collections import deque
import csv
import ctypes
from ctypes import wintypes
from dataclasses import dataclass
import datetime as dt
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib
from importlib.util import find_spec
import ipaddress
import json
import math
import os
import platform
import re
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
from typing import Any, Callable
from urllib.parse import quote, urlencode, urlsplit
import urllib.request
import warnings
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
from panel_live import project_readings, publish_live


DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 18765
SCHEMA_VERSION = 1
SNAPSHOT_INTERVAL_SECONDS = 1.0
SNAPSHOT_MAX_AGE_SECONDS = 3.0
CPU_INITIAL_SAMPLE_WAIT_SECONDS = 0.05
GPU_CACHE_TTL_SECONDS = 1.0
GPU_FAILURE_CACHE_TTL_SECONDS = 3.0
GPU_LAST_GOOD_MAX_AGE_SECONDS = 30.0
NVIDIA_SMI_TIMEOUT_SECONDS = 0.8
WEATHER_CACHE_TTL_SECONDS = 600.0
WEATHER_FAILURE_CACHE_TTL_SECONDS = 30.0
DEFAULT_LHM_SENSOR_URLS = (
    "http://127.0.0.1:18085/data.json",
    "http://127.0.0.1:8085/data.json",
)
LHM_SENSOR_CACHE_TTL_SECONDS = 1.0
LHM_SENSOR_FAILURE_CACHE_TTL_SECONDS = 2.0
LHM_STALE_ALERT_SECONDS = 3.0
LHM_LAST_GOOD_MAX_AGE_SECONDS = 20.0
PHYSICAL_DISK_TOPOLOGY_TTL_SECONDS = 60.0
PHYSICAL_DISK_TOPOLOGY_FAILURE_TTL_SECONDS = 10.0
SMALL_REMOVABLE_DISK_BYTES = 32_000_000_000
NETWORK_LATENCY_TTL_SECONDS = 2.0
NETWORK_PING_TIMEOUT_MS = 1000
NETWORK_JITTER_MAX_GAP_SECONDS = 15.0
NETWORK_PING_TARGET = "223.6.6.6"
NETWORK_INTERFACE_CACHE_TTL_SECONDS = 300.0
NETWORK_INTERFACE_FAILURE_TTL_SECONDS = 30.0
# The collector writes the hardware/FPS lane every second. Keep this cache
# shorter than one display tick so a 1 Hz renderer never deliberately carries
# the same database snapshot for a second extra tick.
TIMEAUDIT_CACHE_TTL_SECONDS = 0.75
TIMEAUDIT_CONNECT_TIMEOUT_SECONDS = 3.0
# The read runs off the render path. Allow short database stalls on both
# reconnect and query without making an expired sample usable again or
# extending the close budget.
TIMEAUDIT_QUERY_TIMEOUT_SECONDS = 3.0
TIMEAUDIT_CLOSE_TIMEOUT_SECONDS = 1.0
FPS_SAMPLE_FRESH_SECONDS = 10.0
TOP_PROCESSES_CACHE_TTL_SECONDS = 5.0
TOP_PROCESSES_HELPER_MAX_AGE_SECONDS = 10.0
DEFAULT_DISPLAY_TIMEZONE = "Asia/Shanghai"
DEFAULT_DISPLAY_TZINFO = dt.timezone(dt.timedelta(hours=8), name="CST")
DEFAULT_TIMEAUDIT_DB_HOST_PORT = 45432
LEGACY_TIMEAUDIT_DB_HOST_PORT = 55432


def _configured_timeaudit_host_port(environ: Mapping[str, str]) -> int:
    raw_value = environ.get(
        "TIMEAUDIT_DB_HOST_PORT",
        str(DEFAULT_TIMEAUDIT_DB_HOST_PORT),
    )
    try:
        port = int(raw_value)
    except (TypeError, ValueError):
        return DEFAULT_TIMEAUDIT_DB_HOST_PORT
    if not 1 <= port <= 65535:
        return DEFAULT_TIMEAUDIT_DB_HOST_PORT
    return port


def _configured_timeaudit_dsn(
    environ: Mapping[str, str] | None = None,
) -> str | None:
    source = environ if environ is not None else os.environ
    if environ is None and os.name == "nt":
        # A long-lived watchdog may still hold credentials from before rotation.
        import winreg

        source = dict(os.environ)
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as user_env:
                for name in ("TIMEAUDIT_DB_PASSWORD", "TIMEAUDIT_DSN"):
                    try:
                        value, kind = winreg.QueryValueEx(user_env, name)
                    except OSError:
                        continue
                    if kind in (winreg.REG_SZ, winreg.REG_EXPAND_SZ):
                        source[name] = value
        except OSError:
            pass
    explicit = (source.get("TIMEAUDIT_DSN") or "").strip()
    host_port = _configured_timeaudit_host_port(source)

    if explicit:
        try:
            parsed = urlsplit(explicit)
            local_host = (parsed.hostname or "").lower() in {
                "127.0.0.1",
                "localhost",
                "::1",
            }
            if local_host and parsed.port == LEGACY_TIMEAUDIT_DB_HOST_PORT:
                legacy_suffix = f":{LEGACY_TIMEAUDIT_DB_HOST_PORT}"
                if parsed.netloc.endswith(legacy_suffix):
                    migrated_netloc = (
                        parsed.netloc[: -len(legacy_suffix)] + f":{host_port}"
                    )
                    return parsed._replace(netloc=migrated_netloc).geturl()
        except ValueError:
            return explicit
        return explicit

    password = source.get("TIMEAUDIT_DB_PASSWORD")
    user = (source.get("TIMEAUDIT_DB_USER") or "").strip()
    # There is no built-in account: without an explicit user the FPS
    # database read stays disabled rather than guessing one.
    if not password or not user:
        return None
    encoded_password = quote(password, safe="")
    username = quote(user, safe="")
    hostname = (source.get("TIMEAUDIT_DB_HOST") or "").strip() or "127.0.0.1"
    database = quote((source.get("TIMEAUDIT_DB_NAME") or "").strip() or "time_audit", safe="")
    if ":" in hostname and not hostname.startswith("["):
        hostname = f"[{hostname}]"
    return (
        f"postgresql://{username}:{encoded_password}"
        f"@{hostname}:{host_port}/{database}"
    )


TIMEAUDIT_DSN = _configured_timeaudit_dsn()
CONFIG_PATH = os.environ.get(
    "TURZX_SIDE_SCREEN_CONFIG",
    os.path.join(os.path.dirname(__file__), "config.json"),
)
WEATHER_SHIM_BASE_URL = "http://127.0.0.1:18080"
TOP_PROCESSES_CACHE_PATH = os.environ.get(
    "TURZX_TOP_PROCESSES_CACHE",
    os.path.join(os.path.dirname(__file__), "out", "top-processes.json"),
)
DATA_TRUST_LOG_PATH = os.environ.get(
    "TURZX_DATA_TRUST_LOG",
    os.path.join(os.path.dirname(__file__), "out", "data-trust.jsonl"),
)
DATA_TRUST_LOG_INTERVAL_SECONDS = 5.0
DATA_TRUST_LOG_MAX_BYTES = 2 * 1024 * 1024
DATA_TRUST_LOG_BACKUP_COUNT = 2
_sequence = 0
_gpu_cache_value: dict[str, Any] | None = None
_gpu_cache_expires_at = 0.0
_gpu_last_good_value: dict[str, Any] | None = None
_gpu_last_good_at = 0.0
_lhm_cache_value: dict[str, Any] | None = None
_lhm_cache_expires_at = 0.0
_lhm_cache_lock = threading.Lock()
_lhm_refreshing = False
_lhm_last_good_url: str | None = None
_lhm_last_success_at = 0.0
_lhm_last_refresh_failed = False
_physical_disk_topology_cache_value: list[dict[str, Any]] | None = None
_physical_disk_topology_cache_expires_at = 0.0
_physical_disk_topology_cache_lock = threading.Lock()
_physical_disk_topology_refreshing = False
_timeaudit_cache_value: dict[str, Any] | None = None
_timeaudit_cache_expires_at = 0.0
_timeaudit_cache_lock = threading.Lock()
_timeaudit_refreshing = False
_timeaudit_worker = threading.local()
_weather_cache_value: dict[str, Any] | None = None
_weather_cache_expires_at = 0.0
_weather_cache_key: str | None = None
_weather_cache_lock = threading.Lock()
_weather_refreshing = False
_weather_refresh_thread: threading.Thread | None = None
_config_cache: tuple[float, dict[str, Any]] | None = None
_top_processes_cache_value: list[dict[str, Any]] | None = None
_top_processes_cache_expires_at = 0.0
_top_processes_cache_limit = 0
_top_processes_cache_lock = threading.Lock()
_top_processes_refreshing = False
_data_trust_log_lock = threading.Lock()
_data_trust_last_logged_at = 0.0
_data_trust_last_log_key: str | None = None
_network_interface_cache_value: str | None = None
_network_interface_cache_expires_at = 0.0
_network_interface_cache_lock = threading.Lock()
_network_interface_refreshing = False
_cpu_history: deque[float] = deque(maxlen=120)
_gpu_history: deque[float] = deque(maxlen=120)
_snapshot_build_lock = threading.Lock()

DRIVE_TYPE_NAMES = {
    0: "unknown",
    1: "no_root_dir",
    2: "removable",
    3: "fixed",
    4: "network",
    5: "cdrom",
    6: "ramdisk",
}


def display_time_iso_from_utc(
    value: dt.datetime,
    timezone_name: str | None = None,
) -> str:
    if value.tzinfo is None:
        value = value.replace(tzinfo=dt.timezone.utc)
    return (
        value.astimezone(display_tzinfo(timezone_name))
        .replace(microsecond=0)
        .isoformat()
    )


def display_tzinfo(timezone_name: str | None = None) -> dt.tzinfo:
    name = timezone_name or configured_timezone_name()
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError):
        return DEFAULT_DISPLAY_TZINFO


def configured_timezone_name() -> str:
    config = _load_config()
    time_config = config.get("time") if isinstance(config.get("time"), dict) else {}
    value = time_config.get("timezone")
    if isinstance(value, str) and value.strip():
        return value.strip()
    return DEFAULT_DISPLAY_TIMEZONE


def utc_now_iso() -> str:
    return (
        dt.datetime.now(dt.timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


def next_sequence() -> int:
    global _sequence
    _sequence += 1
    return _sequence


def empty_snapshot() -> dict[str, Any]:
    return {
        "schema_version": SCHEMA_VERSION,
        "palette": "B",
        "timestamp_unix_ms": 0,
        "sequence": 0,
        "time": None,
        "weather": {
            "city": None,
            "summary": None,
            "condition": None,
            "temperature_celsius": None,
            "temperature_c": None,
            "temperature_text": None,
            "high_temperature_celsius": None,
            "low_temperature_celsius": None,
            "rain_probability_percent": None,
            "aqi": None,
            "humidity_percent": None,
            "wind_text": None,
            "source": "fallback",
            "status": "unavailable",
            "updated_at": None,
        },
        "alert": {
            "level": "ok",
            "message": None,
            "items": [],
        },
        "foreground_app": {
            "title": None,
            "process_id": None,
            "process_name": None,
            "exe_path": None,
            "source": "fallback",
        },
        "cpu": {
            "model": None,
            "usage_percent": None,
            "temperature_celsius": None,
            "power_watts": None,
            "clock_ghz": None,
            "clock_mhz": None,
            "core_voltage": None,
            "load_history_percent": [],
            "logical_count": os.cpu_count(),
            "status": "idle",
            "source": "fallback",
        },
        "gpu": {
            "model": None,
            "usage_percent": None,
            "temperature_c": None,
            "temperature_celsius": None,
            "name": None,
            "power_watts": None,
            "core_voltage": None,
            "core_clock_mhz": None,
            "core_clock_ghz": None,
            "memory_clock_mhz": None,
            "memory_clock_ghz": None,
            "mem_clock_mhz": None,
            "vram_used_gb": None,
            "vram_total_gb": None,
            "load_history_percent": [],
            "status": "idle",
            "source": "fallback",
        },
        "fps": {
            "current": None,
            "average": None,
            "low_1_percent": None,
            "frame_time_ms": None,
            "status": "idle",
            "source": "fallback",
            "sample_age_seconds": None,
            "detail": None,
        },
        "memory": {
            "used_percent": None,
            "used_gb": None,
            "available_gb": None,
            "total_gb": None,
            "vram_usage_percent": None,
            "vram_used_gb": None,
            "vram_total_gb": None,
            "motherboard_temperature_celsius": None,
            "module_temperatures_celsius": [],
            "source": "fallback",
        },
        "disks": [],
        "physical_disks": [],
        "network": {
            "rx_bytes_per_sec": None,
            "tx_bytes_per_sec": None,
            "download_bytes_per_second": None,
            "upload_bytes_per_second": None,
            "ping_ms": None,
            "jitter_ms": None,
            "packet_loss_percent": None,
            "dpc_percent": None,
            "latency_status": "connecting",
            "addresses": [],
            "source": "stdlib",
        },
        "top_processes": [],
        "ai_usage": None,
        "health": {
            "status": "ok",
            "detail": None,
            "dpc_latency_us": None,
            "hard_page_faults_per_second": None,
            "refresh_interval_seconds": None,
            "generated_at": None,
            "errors": [],
        },
        "trust": {
            "score": 0,
            "level": "unknown",
            "summary": None,
            "worst_component": None,
            "missing_count": 0,
            "fallback_count": 0,
            "stale_count": 0,
            "log_path": "out/data-trust.jsonl",
            "items": [],
        },
    }


def build_snapshot(*, nonblocking_gpu: bool = False) -> dict[str, Any]:
    # Synchronous callers share sampler baselines and history buffers.
    with _snapshot_build_lock:
        return _build_snapshot_unlocked(nonblocking_gpu=nonblocking_gpu)


def _snapshot_collectors(nonblocking_gpu: bool) -> dict[str, Callable[[], Any]]:
    return {
        "weather": read_weather_snapshot,
        "foreground_app": read_foreground_app,
        "cpu": read_cpu_snapshot,
        "gpu": read_gpu_snapshot_background if nonblocking_gpu else read_gpu_snapshot,
        "fps": read_fps_snapshot,
        "memory": read_memory_snapshot,
        "disks": enumerate_disks,
        "physical_disks": lambda: read_physical_disks(include_sensors=False),
        "network": read_network_snapshot,
        "_apps": _read_process_snapshot,
    }


def _read_display_settings() -> tuple[dt.tzinfo, float | None]:
    return display_tzinfo(), _configured_refresh_interval_seconds()


def _build_snapshot_unlocked(*, nonblocking_gpu: bool = False) -> dict[str, Any]:
    values = {}
    errors: list[dict[str, str]] = []
    for key, collector in _snapshot_collectors(nonblocking_gpu).items():
        try:
            values[key] = collector()
        except Exception as exc:
            errors.append({"component": key, "error": f"{type(exc).__name__}: {exc}"})
    snapshot = _assemble_snapshot(
        values, errors, read_lhm_sensor_snapshot(), _read_display_settings(), _DPC_TIME_SAMPLER.sample(),
    )
    _publish_snapshot_files(snapshot)
    return snapshot


def _assemble_snapshot(
    values: dict[str, Any],
    errors: list[dict[str, str]],
    lhm_sensors: dict[str, Any],
    display_settings: tuple[dt.tzinfo, float | None],
    dpc_percent: float | None,
) -> dict[str, Any]:
    snapshot = empty_snapshot()
    # Sensor overlays update only the outer metric dictionaries, owned by this snapshot.
    snapshot.update({key: dict(value) if isinstance(value, dict) else value for key, value in values.items()})
    snapshot.update(snapshot.pop("_apps", {}))
    screen = _load_config().get("screen")
    if isinstance(screen, dict) and str(screen.get("palette")).upper() == "A":
        snapshot["palette"] = "A"
    snapshot["physical_disks"] = [dict(disk) for disk in snapshot["physical_disks"]]
    timezone, refresh_interval = display_settings
    now_dt = dt.datetime.now(dt.timezone.utc)
    snapshot["timestamp_unix_ms"] = int(now_dt.timestamp() * 1000)
    snapshot["sequence"] = next_sequence()
    snapshot["time"] = now_dt.astimezone(timezone).isoformat(timespec="seconds")
    snapshot["health"]["generated_at"] = now_dt.isoformat(timespec="seconds").replace("+00:00", "Z")
    lhm_sampled_at = lhm_sensors.get("sampled_at_monotonic")
    # The asynchronous read can complete between the source tick and publication.
    if lhm_sampled_at is not None and _lhm_last_success_at > lhm_sampled_at:
        lhm_sensors = read_lhm_sensor_snapshot(refresh=False)
        lhm_sampled_at = lhm_sensors.get("sampled_at_monotonic")
    lhm_within_alert_grace = False
    if lhm_sampled_at is not None:
        lhm_age = time.monotonic() - lhm_sampled_at
        lhm_within_alert_grace = lhm_age < LHM_STALE_ALERT_SECONDS
        if lhm_age > LHM_LAST_GOOD_MAX_AGE_SECONDS:
            lhm_sensors = {"status": "unavailable"}
            errors.append({"component": "lhm", "error": "硬件传感器长期未更新"})
        elif not lhm_within_alert_grace:
            lhm_sensors = dict(lhm_sensors, status="stale")
    _merge_gpu_vram_into_memory(snapshot)
    _merge_lhm_sensors(snapshot, lhm_sensors)
    # Apply the same sensor generation and expiry as CPU/GPU at publication.
    _merge_disk_sensors(snapshot["physical_disks"], lhm_sensors)
    snapshot["physical_disks"].sort(key=_physical_disk_display_sort_key)
    snapshot["health"]["refresh_interval_seconds"] = refresh_interval
    network = snapshot.get("network")
    if isinstance(network, dict) and dpc_percent is not None:
        network["dpc_percent"] = dpc_percent
        network["source"] = _append_source(network.get("source"), "pdh")

    fps = snapshot.get("fps")
    if "fps" not in values:
        failure = next((error["error"] for error in errors if error["component"] == "fps"), None)
        fps.update(status="error" if failure else "connecting", detail=failure)
    read_issue = fps.pop("_read_issue", None)
    _align_displayed_fps(fps, snapshot["foreground_app"])
    if read_issue and read_issue != fps["detail"]:
        fps["detail"] = f"{fps['detail']}，{read_issue}"
    frames = fps.pop("_frame_samples", ())
    _frame_history(fps, frames, now_dt)
    # The overlay can supply live FPS even when the separate frame-time read failed.
    # A focus change or waiting for a frame still follows the aligned display status.
    original = values.get("fps", {})
    fps_health = original if original.get("status") == "error" else fps
    fps_status = fps_health.get("status")
    if "fps" in values and fps_status in {"stale", "error", "waiting_frames"}:
        errors.append(
            {
                "component": "fps",
                "error": str(fps_health.get("detail") or fps_status),
            }
        )
    snapshot["health"]["errors"] = errors
    snapshot["health"]["status"] = "ok" if not errors else "degraded"
    warning = f"采集异常 {len(errors)} 项"
    if fps_status == "waiting_frames":
        warning = "未收到前台帧" if len(errors) == 1 else f"采集异常 {len(errors) - 1} 项，另缺前台帧"
    snapshot["health"]["detail"] = "模块正常运转中" if not errors else warning
    snapshot["alert"] = {
        "level": "ok" if not errors else "warn",
        "message": "系统正常" if not errors else warning,
        "items": [str(item.get("component")) for item in errors],
    }
    snapshot["trust"] = build_trust_snapshot(snapshot)
    stale_hardware = [
        item["label"] for item in snapshot["trust"]["items"]
        if item["component"] in {"cpu", "gpu"} and item["status"] == "stale"
        # Allow brief LHM reuse without hiding separate CPU/GPU probe failures.
        and (not lhm_within_alert_grace or _has_stale_reading(values.get(item["component"])))
    ]
    if fps_status == "waiting_frames" and len(errors) == 1:
        # The middle strip handles waiting. Diagnostics keep the missing frame.
        snapshot["alert"].update(level="ok", message="系统正常")
    if stale_hardware and snapshot["alert"]["level"] == "ok":
        snapshot["alert"]["level"] = "warn"
        snapshot["alert"]["message"] = "/".join(stale_hardware) + "部分指标为上次数据"
    _mark_stale_fields(snapshot, values, lhm_sensors, lhm_within_alert_grace)
    _panel_history.update(snapshot)
    return snapshot


def _mark_stale_fields(snapshot, values, sensors, within_grace):
    # An old NVML reading can coexist with fresh LHM clocks, or vice versa.
    lhm_old = sensors.get("status") == "stale" and not within_grace
    for part in ("cpu", "gpu", "memory"):
        data = snapshot[part]
        old = []
        for field, value in data.items():
            if value is None or not isinstance(value, (float, int, list)) or "history" in field or "count" in field:
                continue
            key = {"temperature_c": "temperature_celsius", "mem_clock_mhz": "memory_clock_mhz"}.get(field, field)
            sensor = ("" if part == "memory" else part + "_") + key.replace("_ghz", "_mhz")
            probe = "gpu" if field.startswith("vram_") else part
            stale = lhm_old if sensors.get(sensor) is not None else _has_stale_reading(values.get(probe))
            if stale and value != []:
                old.append(field)
        data["stale_fields"] = old


class _PanelHistory(threading.local):
    """The publisher owns the rolling window. Never mutate the source workers' readings."""

    def __init__(self):
        self.rows = deque(maxlen=60)
        self.last_tick = None
        self.since = {}
        try:
            self.cores = _optional_import("psutil").cpu_count(logical=False)
        except Exception:
            self.cores = None

    def update(self, snapshot):
        now = time.monotonic()
        # Absorb sub-second scheduler jitter, leaving gaps only for missed publications.
        step = round(now - self.last_tick) if self.last_tick is not None else 1
        self.last_tick = now
        if step > 1 or step < 0:
            self.since.clear()
            self.rows.extend([{}] * min(60, step - 1))
        elif step == 0 and self.rows:
            self.rows.pop()
        current, active = {}, {}
        self.rows.append(current)
        network = snapshot["network"]
        if network.get("latency_status") == "live":
            current["ping"] = network.get("ping_ms")
        network["ping_history_ms"] = [row.get("ping") for row in self.rows]
        cpu, gpu, memory = snapshot["cpu"], snapshot["gpu"], snapshot["memory"]
        cpu["physical_count"] = self.cores
        alert = snapshot["alert"]

        def series(key, data, field, history=None):
            value = data.get(field) if field not in data.get("stale_fields", ()) else None
            current[key] = value
            if history:
                data[history] = [None] * (60 - len(self.rows)) + [row.get(key) for row in self.rows]
            return value

        def watch(key, value, limit, label, unit="%", disk=None, level="warn"):
            if value is None or value < limit:
                return
            start = active[key] = self.since.get(key, now)
            if now - start >= 5 and alert["level"] == "ok":
                alert.update(level=level, message=f"{label} {value:.0f}{unit}",
                             duration_seconds=int(now - start), disk_id=disk)

        if alert["level"] == "warn":
            cause = (alert["message"], *alert["items"])
            active[cause] = self.since.get(cause, now)
            alert["duration_seconds"] = int(now - active[cause])
        for name, data, limit in (("CPU", cpu, 90), ("GPU", gpu, 85)):
            key = name + "温度"
            watch(key, series(key, data, "temperature_celsius", "temperature_history_celsius"), limit, key, "°C")
        for disk in snapshot["physical_disks"]:
            key = _physical_disk_key(disk)
            disk_id, _, _, drives = key
            label = "系统盘" if "C:" in drives else "/".join(drives) or f"磁盘 {disk_id}"
            value = series(key, disk, "activity_percent", "activity_history_percent")
            watch(key, value, 95, label + "活动率", disk=disk_id)
        for field, name in (("used_percent", "内存"), ("vram_usage_percent", "显存")):
            watch(name, series(name, memory, field), 90, name + "占用")
        for name, data in (("CPU", cpu), ("GPU", gpu)):
            value = series(name, data, "usage_percent", "usage_history_percent")
            watch(name, value, 95, name + "负载", level="info")
        self.since = active


def _publish_snapshot_files(snapshot: dict[str, Any]) -> None:
    # Both live files count the renderer's old-value labels. The sampler's trust
    # and scores still describe source reuse, including the short LHM grace period.
    hardware = {"usage_percent", "temperature_celsius", "power_watts", "core_voltage"}
    visible = {
        "cpu": hardware | {"clock_ghz"},
        "gpu": hardware | {"core_clock_ghz", "memory_clock_ghz"},
        "memory": {"used_percent", "vram_usage_percent", "motherboard_temperature_celsius",
                   "module_temperatures_celsius"},
    }
    stale = {name for name, fields in visible.items() if fields.intersection(snapshot[name].get("stale_fields", ()))}
    stale.update(name for name in ("weather", "fps") if snapshot[name].get("status") == "stale")
    if snapshot["network"].get("latency_status") == "stale":
        stale.add("network")
    if any({"temperature_celsius", "activity_percent"}.intersection(d.get("stale_fields", ()))
           for d in snapshot["physical_disks"][:4]):
        stale.add("disks")

    trust = snapshot["trust"]
    items = [dict(item) for item in trust["items"]]
    for item in items:
        if item["component"] in stale:
            item["status"] = "stale"
        elif item["status"] == "stale":
            item["status"] = "missing" if item["score"] < 50 else "warn" if item["missing_count"] or item["fallback"] else "ok"
    published = dict(snapshot, trust=dict(trust, items=items, stale_count=len(stale)))
    published["trust"]["metrics"] = project_readings(published)
    _maybe_write_data_trust_log(published)
    publish_live(published)


def build_trust_snapshot(snapshot: dict[str, Any]) -> dict[str, Any]:
    items = [
        _trust_cpu(snapshot.get("cpu")),
        _trust_gpu(snapshot.get("gpu")),
        _trust_fps(snapshot.get("fps")),
        _trust_weather(snapshot.get("weather")),
        _trust_memory(snapshot.get("memory")),
        _trust_disks(snapshot.get("physical_disks")),
        _trust_network(snapshot.get("network")),
        _trust_apps(snapshot.get("top_processes")),
        _trust_health(snapshot.get("health")),
    ]
    weights = {
        "cpu": 16,
        "gpu": 16,
        "fps": 10,
        "weather": 12,
        "memory": 10,
        "disks": 10,
        "network": 12,
        "apps": 10,
        "health": 4,
    }
    total_weight = sum(weights.get(str(item.get("component")), 1) for item in items)
    weighted = sum(_trust_item_score(item) * weights.get(str(item.get("component")), 1) for item in items)
    score = int(round(weighted / total_weight)) if total_weight else 0
    missing_count = sum(1 for item in items if int(item.get("missing_count") or 0) > 0)
    missing_field_count = sum(int(item.get("missing_count") or 0) for item in items)
    fallback_count = sum(1 for item in items if item.get("fallback"))
    stale_count = sum(1 for item in items if item.get("status") == "stale")
    worst = min(items, key=lambda item: (_trust_item_score(item), str(item.get("component")))) if items else None
    level = "ok"
    if score < 35:
        level = "bad"
    elif score < 90 or missing_count > 0 or fallback_count > 0 or stale_count > 0:
        level = "warn"
    return {
        "score": score,
        "level": level,
        "summary": f"可信度 {score}/100",
        "worst_component": None if worst is None else worst.get("component"),
        "worst_label": None if worst is None else worst.get("label"),
        "missing_count": missing_count,
        "missing_field_count": missing_field_count,
        "fallback_count": fallback_count,
        "stale_count": stale_count,
        "log_path": "out/data-trust.jsonl",
        "items": items,
    }


def _trust_cpu(cpu: Any) -> dict[str, Any]:
    data = cpu if isinstance(cpu, dict) else {}
    score = 100
    missing: list[str] = []
    if _parse_float(data.get("usage_percent")) is None:
        missing.append("usage")
        score = min(score, 25)
    for key in ("temperature_celsius", "power_watts", "clock_mhz", "core_voltage"):
        if _parse_float(data.get(key)) is None:
            missing.append(key)
            score -= 5
    source = _empty_to_none(data.get("source")) or "fallback"
    stale = _has_stale_reading(data)
    fallback = _is_fallback_source(source)
    if fallback:
        score = min(score, 75)
    if stale:
        score = min(score, 85)
    item = _trust_item("cpu", "CPU", score, source, missing, fallback, _detail_from_missing("CPU", missing))
    if stale:
        item["status"] = "stale"
        item["detail"] = "CPU 部分指标沿用上次读数"
    return item


def _trust_gpu(gpu: Any) -> dict[str, Any]:
    data = gpu if isinstance(gpu, dict) else {}
    score = 100
    missing: list[str] = []
    if _parse_float(data.get("usage_percent")) is None:
        missing.append("usage")
        score = min(score, 25)
    for key in ("temperature_celsius", "power_watts", "core_clock_mhz", "memory_clock_mhz", "core_voltage"):
        if _parse_float(data.get(key)) is None:
            missing.append(key)
            score -= 4
    source = _empty_to_none(data.get("source")) or "fallback"
    stale = _has_stale_reading(data)
    fallback = _is_fallback_source(source)
    if fallback:
        score = min(score, 75)
    if stale:
        score = min(score, 85)
    item = _trust_item("gpu", "GPU", score, source, missing, fallback, _detail_from_missing("GPU", missing))
    if stale:
        item["status"] = "stale"
        item["detail"] = "GPU 部分指标沿用上次读数"
    return item


def _trust_fps(fps: Any) -> dict[str, Any]:
    data = fps if isinstance(fps, dict) else {}
    source = _empty_to_none(data.get("source")) or "fallback"
    status = (_empty_to_none(data.get("status")) or "error").lower()
    missing: list[str] = []
    fallback = False

    if status == "active":
        score = 100
        if _parse_float(data.get("current")) is None:
            missing.append("current")
            score = 45
        if data.get("current") != 0 and _parse_float(data.get("frame_time_ms")) is None:
            missing.append("frame_time")
            score = min(score, 80)
        detail = data.get("detail") or "已收到帧数据"
    elif status == "waiting_frames":
        score = 45
        missing.append("current")
        detail = data["detail"]
    elif status == "idle":
        score = 100
        detail = str(data.get("detail") or "TimeAudit 正常，当前没有游戏帧")
    elif status == "disabled":
        score = 100
        detail = "FPS 采集未启用"
    elif status == "connecting":
        score = 90
        detail = str(data.get("detail") or "正在连接 TimeAudit 帧源")
    elif status == "stale":
        score = 55
        detail = str(data.get("detail") or "帧数据已过期")
    else:
        score = 25
        missing.append("collector")
        detail = str(data.get("detail") or "帧采集异常")

    item = _trust_item("fps", "FPS", score, source, missing, fallback, detail)
    if status in {"connecting", "stale", "error", "disabled", "waiting_frames"}:
        item["status"] = status
    return item


def _trust_weather(weather: Any) -> dict[str, Any]:
    data = weather if isinstance(weather, dict) else {}
    source = _empty_to_none(data.get("source")) or "fallback"
    missing: list[str] = []
    score = 100
    if _empty_to_none(data.get("city")) is None:
        missing.append("city")
        score -= 10
    if _parse_float(data.get("temperature_celsius") if data.get("temperature_celsius") is not None else data.get("temperature_c")) is None:
        missing.append("temperature")
        score = min(score, 45)
    if _empty_to_none(data.get("condition")) is None and _empty_to_none(data.get("summary")) is None:
        missing.append("condition")
        score -= 10
    fallback = _is_fallback_source(source)
    if fallback:
        score = min(score, 65)
    return _trust_item("weather", "天气", score, source, missing, fallback, _detail_from_missing("天气", missing))


def _trust_memory(memory: Any) -> dict[str, Any]:
    data = memory if isinstance(memory, dict) else {}
    source = _empty_to_none(data.get("source")) or "fallback"
    missing: list[str] = []
    score = 100
    if _parse_float(data.get("ram_usage_percent") if data.get("ram_usage_percent") is not None else data.get("used_percent")) is None:
        missing.append("ram")
        score = min(score, 45)
    if _parse_float(data.get("vram_usage_percent")) is None:
        score -= 8
    fallback = _is_fallback_source(source)
    if fallback and missing:
        score = min(score, 70)
    return _trust_item("memory", "内存", score, source, missing, fallback and bool(missing), _detail_from_missing("内存", missing))


def _trust_disks(disks: Any) -> dict[str, Any]:
    disk_list = disks if isinstance(disks, list) else []
    missing: list[str] = []
    score = 100
    if not disk_list:
        missing.append("drives")
        score = 45
    else:
        bad_rows = 0
        for disk in disk_list:
            if (
                not isinstance(disk, dict)
                or (
                    _empty_to_none(disk.get("device_id")) is None
                    and _empty_to_none(disk.get("drive")) is None
                )
                or _parse_float(
                    disk.get("used_percent")
                    if disk.get("used_percent") is not None
                    else disk.get("usage_percent")
                )
                is None
            ):
                bad_rows += 1
        if bad_rows:
            missing.append(f"{bad_rows}rows")
            score = max(60, 100 - bad_rows * 10)
    sources = {
        _empty_to_none(disk.get("source"))
        for disk in disk_list
        if isinstance(disk, dict) and _empty_to_none(disk.get("source")) is not None
    }
    source = "+".join(sorted(sources)) if sources else "win32_cim"
    stale = any(_is_stale_source(disk_source) for disk_source in sources)
    if stale:
        score = min(score, 85)
    item = _trust_item("disks", "磁盘", score, source, missing, False, _detail_from_missing("磁盘", missing))
    if stale:
        item["status"] = "stale"
        item["detail"] = "磁盘温度沿用上次读数"
    return item


def _trust_network(network: Any) -> dict[str, Any]:
    data = network if isinstance(network, dict) else {}
    source = _empty_to_none(data.get("source")) or "stdlib"
    missing: list[str] = []
    score = 100
    if _parse_float(data.get("download_bytes_per_second") if data.get("download_bytes_per_second") is not None else data.get("rx_bytes_per_sec")) is None:
        missing.append("download")
        score = min(score, 50)
    if _parse_float(data.get("upload_bytes_per_second") if data.get("upload_bytes_per_second") is not None else data.get("tx_bytes_per_sec")) is None:
        missing.append("upload")
        score = min(score, 50)
    if _parse_float(data.get("ping_ms")) is None:
        missing.append("ping")
        score = min(score, 82)
    if _parse_float(data.get("jitter_ms")) is None:
        score -= 4
    fallback = _is_fallback_source(source)
    return _trust_item("network", "网络", score, source, missing, fallback, _detail_from_missing("网络", missing))


def _trust_apps(processes: Any) -> dict[str, Any]:
    process_list = processes if isinstance(processes, list) else []
    missing: list[str] = []
    score = 100
    if not process_list:
        missing.append("processes")
        score = 45
    else:
        with_cpu = [item for item in process_list if isinstance(item, dict) and _parse_float(item.get("cpu_percent")) is not None]
        if not with_cpu:
            missing.append("cpu_delta")
            score = 72
    return _trust_item("apps", "应用", score, "top_processes_helper", missing, False, _detail_from_missing("应用", missing))


def _trust_health(health: Any) -> dict[str, Any]:
    data = health if isinstance(health, dict) else {}
    errors = data.get("errors") if isinstance(data.get("errors"), list) else []
    missing = [str(error.get("component") if isinstance(error, dict) else "error") for error in errors]
    score = 100 if not errors else max(50, 100 - len(errors) * 25)
    return _trust_item("health", "采集", score, "metrics_agent", missing, False, "模块正常" if not errors else f"采集异常 {len(errors)} 项")


def _trust_item(
    component: str,
    label: str,
    score: float,
    source: str,
    missing: list[str],
    fallback: bool,
    detail: str,
) -> dict[str, Any]:
    normalized_score = max(0, min(100, int(round(score))))
    status = "ok"
    if normalized_score < 50:
        status = "missing"
    elif normalized_score < 90 or missing or fallback:
        status = "warn"
    return {
        "component": component,
        "label": label,
        "score": normalized_score,
        "status": status,
        "source": source,
        "missing": missing,
        "missing_count": len(missing),
        "fallback": bool(fallback),
        "detail": detail,
    }


def _trust_item_score(item: dict[str, Any]) -> int:
    try:
        return int(item.get("score") or 0)
    except (TypeError, ValueError):
        return 0


def _is_fallback_source(source: Any) -> bool:
    text = (_empty_to_none(source) or "").lower()
    return not text or text == "fallback" or text.endswith("+fallback")


def _is_stale_source(source: Any) -> bool:
    text = (_empty_to_none(source) or "").lower()
    return any(
        token == "stale" or token.endswith("_stale")
        for token in text.split("+")
    )


def _has_stale_reading(data: Any) -> bool:
    return isinstance(data, dict) and (
        data.get("status") == "stale" or _is_stale_source(data.get("source"))
    )


def _detail_from_missing(label: str, missing: list[str]) -> str:
    if not missing:
        return f"{label} 数据完整"
    return f"{label} 缺 " + "/".join(missing[:3])


def write_data_trust_log(
    log_path: str | os.PathLike[str],
    trust: dict[str, Any],
    timestamp_unix_ms: int | None = None,
    *,
    max_bytes: int = DATA_TRUST_LOG_MAX_BYTES,
    backup_count: int = DATA_TRUST_LOG_BACKUP_COUNT,
) -> None:
    target = os.fspath(log_path)
    parent = os.path.dirname(target)
    if parent:
        os.makedirs(parent, exist_ok=True)
    payload = {
        "timestamp_unix_ms": int(timestamp_unix_ms if timestamp_unix_ms is not None else time.time() * 1000),
        "score": trust.get("score"),
        "level": trust.get("level"),
        "worst_component": trust.get("worst_component"),
        "worst_label": trust.get("worst_label"),
        "missing_count": trust.get("missing_count"),
        "missing_field_count": trust.get("missing_field_count"),
        "fallback_count": trust.get("fallback_count"),
        "stale_count": trust.get("stale_count"),
        "items": trust.get("items", []),
    }
    if "metrics" in trust:
        payload["metrics"] = trust["metrics"]
    encoded = (
        json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    ).encode("utf-8")
    if max_bytes > 0:
        _prune_oversized_log_backups(target, backup_count, max_bytes)
        try:
            current_size = os.path.getsize(target)
        except OSError:
            current_size = 0
        if current_size and current_size + len(encoded) > max_bytes:
            _rotate_bounded_log(target, backup_count, max_bytes)
    with open(target, "ab") as handle:
        handle.write(encoded)


def _prune_oversized_log_backups(
    target: str,
    backup_count: int,
    max_bytes: int,
) -> None:
    for index in range(1, max(0, int(backup_count)) + 1):
        backup = f"{target}.{index}"
        try:
            if os.path.getsize(backup) > max_bytes:
                os.remove(backup)
        except FileNotFoundError:
            continue


def _rotate_bounded_log(target: str, backup_count: int, max_bytes: int) -> None:
    count = max(0, int(backup_count))
    if count == 0:
        try:
            os.remove(target)
        except FileNotFoundError:
            pass
        return

    oldest = f"{target}.{count}"
    try:
        os.remove(oldest)
    except FileNotFoundError:
        pass
    for index in range(count - 1, 0, -1):
        source = f"{target}.{index}"
        destination = f"{target}.{index + 1}"
        try:
            if max_bytes > 0 and os.path.getsize(source) > max_bytes:
                os.remove(source)
            else:
                os.replace(source, destination)
        except FileNotFoundError:
            continue
    try:
        if max_bytes > 0 and os.path.getsize(target) > max_bytes:
            os.remove(target)
        else:
            os.replace(target, f"{target}.1")
    except FileNotFoundError:
        pass


def _maybe_write_data_trust_log(snapshot: dict[str, Any]) -> None:
    global _data_trust_last_logged_at, _data_trust_last_log_key

    trust = snapshot.get("trust")
    if not isinstance(trust, dict):
        return
    key = f"{trust.get('level')}:{trust.get('score')}:{trust.get('worst_component')}:{trust.get('missing_count')}:{trust.get('fallback_count')}"
    key += str([(item["component"], item["status"], item["missing_count"]) for item in trust["items"]])
    key += str(trust.get("metrics"))
    now = time.monotonic()
    with _data_trust_log_lock:
        if _data_trust_last_log_key == key and now - _data_trust_last_logged_at < DATA_TRUST_LOG_INTERVAL_SECONDS:
            return
        try:
            write_data_trust_log(
                DATA_TRUST_LOG_PATH,
                trust,
                timestamp_unix_ms=_parse_int(str(snapshot.get("timestamp_unix_ms"))) or int(time.time() * 1000),
            )
        except OSError:
            return
        _data_trust_last_logged_at = now
        _data_trust_last_log_key = key


def _configured_weather_request(weather_config, environ=None):
    source = os.environ if environ is None else environ
    city = _empty_to_none(weather_config.get("city")) or _empty_to_none(
        source.get("TURZX_WEATHER_CITY")
    )
    location = _empty_to_none(weather_config.get("location")) or _empty_to_none(
        source.get("TURZX_WEATHER_LOCATION")
    )
    return city, location or "configured"


def read_weather_snapshot() -> dict[str, Any]:
    config = _load_config()
    weather_config = config.get("weather") if isinstance(config.get("weather"), dict) else {}
    city, location = _configured_weather_request(weather_config)
    cache_key = f"{city or ''}|{location}"
    now = time.monotonic()
    with _weather_cache_lock:
        cache_matches = (
            _weather_cache_value is not None
            and _weather_cache_key == cache_key
        )
        if cache_matches and now < _weather_cache_expires_at:
            return dict(_weather_cache_value)

        _start_weather_refresh_locked(city, location, cache_key)
        if cache_matches and _weather_cache_value.get("source") != "fallback":
            stale = dict(_weather_cache_value or {})
            if stale.get("source") == "weather_shim":
                stale["source"] = "weather_shim_stale"
            stale["status"] = "stale"
            return stale
        return _fallback_weather_snapshot(city, status="connecting")


def _start_weather_refresh_locked(
    city: str | None,
    location: str,
    cache_key: str,
) -> None:
    global _weather_refresh_thread, _weather_refreshing

    if _weather_refreshing:
        return
    _weather_refreshing = True
    _weather_refresh_thread = threading.Thread(
        target=_refresh_weather_cache,
        args=(city, location, cache_key),
        daemon=True,
    )
    _weather_refresh_thread.start()


def _refresh_weather_cache(city: str | None, location: str, cache_key: str) -> None:
    global _weather_cache_expires_at, _weather_cache_key, _weather_cache_value
    global _weather_refreshing

    query = urlencode({"location": location, "lang": "zh"})
    url = f"{WEATHER_SHIM_BASE_URL}/v7/weather/now?{query}"
    try:
        payload = _fetch_json(url, timeout=22.0)  # The shim can make two sequential 10 s requests.
        snapshot = _weather_from_qweather_payload(city, payload)
        succeeded = snapshot.get("source") == "weather_shim"
    except Exception:
        snapshot = _fallback_weather_snapshot(city, status="unavailable")
        succeeded = False

    completed_at = time.monotonic()
    with _weather_cache_lock:
        if (succeeded or _weather_cache_value is None or _weather_cache_key != cache_key
                or _weather_cache_value.get("source") == "fallback"):
            _weather_cache_value = dict(snapshot)
            _weather_cache_key = cache_key
        else:
            stale = dict(_weather_cache_value)
            if stale.get("source") == "weather_shim":
                stale["source"] = "weather_shim_stale"
            stale["status"] = "stale"
            _weather_cache_value = stale
        _weather_cache_expires_at = completed_at + (
            WEATHER_CACHE_TTL_SECONDS
            if succeeded
            else WEATHER_FAILURE_CACHE_TTL_SECONDS
        )
        _weather_refreshing = False


def _reset_weather_cache_for_tests() -> None:
    global _weather_cache_expires_at, _weather_cache_key, _weather_cache_value
    global _weather_refresh_thread, _weather_refreshing

    thread = None
    with _weather_cache_lock:
        thread = _weather_refresh_thread
    if thread is not None and thread.is_alive():
        thread.join(timeout=1.0)
    with _weather_cache_lock:
        _weather_cache_value = None
        _weather_cache_key = None
        _weather_cache_expires_at = 0.0
        _weather_refreshing = False
        _weather_refresh_thread = None


def _weather_from_qweather_payload(city: str | None, payload: dict[str, Any]) -> dict[str, Any]:
    now = payload.get("now") if isinstance(payload, dict) else None
    if not isinstance(now, dict) or str(payload.get("code", "200")) != "200":
        return _fallback_weather_snapshot(city)

    temp = _round_float_or_none(now.get("temp"))
    condition = _empty_to_none(now.get("text"))
    humidity = _round_float_or_none(now.get("humidity"))
    aqi = _round_float_or_none(now.get("aqi"))
    if temp is None and condition is None and humidity is None and aqi is None:
        return _fallback_weather_snapshot(city)
    wind_dir = _empty_to_none(now.get("windDir"))
    wind_scale = _empty_to_none(now.get("windScale"))
    wind_text = None
    if wind_dir and wind_scale:
        wind_text = f"{wind_dir} {wind_scale}级"
    elif wind_dir:
        wind_text = wind_dir
    daily = payload.get("daily")
    daily = daily if isinstance(daily, dict) else {}

    return {
        "city": _weather_display_city(city),
        "summary": condition,
        "condition": condition,
        "temperature_celsius": temp,
        "temperature_c": temp,
        "temperature_text": f"{int(round(temp))}°C" if temp is not None else None,
        "high_temperature_celsius": _round_float_or_none(
            daily.get("temperature_max")
        ),
        "low_temperature_celsius": _round_float_or_none(
            daily.get("temperature_min")
        ),
        "rain_probability_percent": _round_float_or_none(
            daily.get("precipitation_probability_max")
        ),
        "aqi": int(round(aqi)) if aqi is not None else None,
        "humidity_percent": humidity,
        "wind_text": wind_text,
        "source": "weather_shim",
        "status": "live",
        "updated_at": _empty_to_none(payload.get("updateTime")) or _empty_to_none(now.get("obsTime")),
    }


def _fallback_weather_snapshot(
    city: str | None = None,
    *,
    status: str = "unavailable",
) -> dict[str, Any]:
    snapshot = empty_snapshot()["weather"]
    snapshot["city"] = _empty_to_none(city)
    snapshot["status"] = status
    return snapshot


def _weather_display_city(city: str | None) -> str | None:
    return _empty_to_none(city)

def _fetch_json(url: str, timeout: float) -> dict[str, Any]:
    with urllib.request.urlopen(url, timeout=timeout) as response:
        body = response.read().decode("utf-8")
    payload = json.loads(body)
    if not isinstance(payload, dict):
        raise ValueError("JSON payload must be an object")
    return payload


def _load_config() -> dict[str, Any]:
    global _config_cache

    try:
        mtime = os.path.getmtime(CONFIG_PATH)
    except OSError:
        return {}

    cached = _config_cache
    if cached is not None and cached[0] == mtime:
        return cached[1]

    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}

    config = payload if isinstance(payload, dict) else {}
    _config_cache = (mtime, config)
    return config


def read_lhm_sensor_snapshot(*, refresh: bool = True) -> dict[str, Any]:
    now = time.monotonic()
    with _lhm_cache_lock:
        if (
            _lhm_cache_value is not None
            and now < _lhm_cache_expires_at
            and not _lhm_last_refresh_failed
        ):
            live = dict(_lhm_cache_value)
            live["source"] = "lhm"
            live["status"] = "live"
            live["sampled_at_monotonic"] = _lhm_last_success_at
            return live

        if refresh and now >= _lhm_cache_expires_at:
            _start_lhm_sensor_refresh_locked()

        if _lhm_cache_value is not None:
            age = now - _lhm_last_success_at if _lhm_last_success_at > 0 else float("inf")
            if age <= LHM_LAST_GOOD_MAX_AGE_SECONDS:
                stale = dict(_lhm_cache_value)
                stale["source"] = "lhm_stale"
                stale["status"] = "stale"
                stale["sampled_at_monotonic"] = _lhm_last_success_at
                return stale
            return {"source": "lhm", "status": "unavailable", "sampled_at_monotonic": _lhm_last_success_at}

        status = "unavailable" if _lhm_last_refresh_failed else "connecting"
        return {"source": "lhm", "status": status}


def _start_lhm_sensor_refresh_locked() -> None:
    global _lhm_refreshing

    if _lhm_refreshing:
        return
    _lhm_refreshing = True
    thread = threading.Thread(target=_refresh_lhm_sensor_cache, daemon=True)
    thread.start()


def _refresh_lhm_sensor_cache() -> None:
    global _lhm_cache_expires_at, _lhm_cache_value, _lhm_last_refresh_failed
    global _lhm_last_success_at, _lhm_refreshing

    try:
        payload, endpoint_url = _fetch_lhm_sensor_payload()
        snapshot = _lhm_sensor_snapshot_from_payload(payload)
        snapshot["endpoint_url"] = endpoint_url
    except Exception:
        snapshot = None

    with _lhm_cache_lock:
        completed_at = time.monotonic()
        if snapshot is not None:
            _lhm_cache_value = dict(snapshot)
            _lhm_last_success_at = completed_at
            _lhm_last_refresh_failed = False
            ttl = LHM_SENSOR_CACHE_TTL_SECONDS
        else:
            _lhm_last_refresh_failed = True
            ttl = LHM_SENSOR_FAILURE_CACHE_TTL_SECONDS
        _lhm_cache_expires_at = completed_at + ttl
        _lhm_refreshing = False


def _reset_lhm_cache_for_tests() -> None:
    global _lhm_cache_expires_at, _lhm_cache_value, _lhm_last_good_url
    global _lhm_last_refresh_failed, _lhm_last_success_at, _lhm_refreshing

    with _lhm_cache_lock:
        _lhm_cache_value = None
        _lhm_cache_expires_at = 0.0
        _lhm_last_good_url = None
        _lhm_last_success_at = 0.0
        _lhm_last_refresh_failed = False
        _lhm_refreshing = False


def _fetch_lhm_sensor_payload() -> tuple[dict[str, Any], str]:
    global _lhm_last_good_url

    errors: list[Exception] = []
    for url in _lhm_sensor_url_candidates():
        try:
            payload = _fetch_json(url, timeout=0.8)
        except Exception as exc:
            errors.append(exc)
            continue
        _lhm_last_good_url = url
        return payload, url
    if errors:
        raise errors[-1]
    raise OSError("no LibreHardwareMonitor endpoint configured")


def _lhm_sensor_url_candidates() -> list[str]:
    values: list[Any] = []
    for env_name in (
        "TURZX_LHM_SENSOR_URLS",
        "TURZX_LHM_SENSOR_URL",
        "LHM_SENSOR_URL",
    ):
        raw = os.environ.get(env_name)
        if raw:
            values.extend(part for part in re.split(r"[;,]", raw) if part.strip())

    config = _load_config()
    metrics = config.get("metrics") if isinstance(config.get("metrics"), dict) else {}
    lhm = config.get("lhm") if isinstance(config.get("lhm"), dict) else {}
    for value in (
        metrics.get("lhmUrls"),
        metrics.get("lhmUrl"),
        lhm.get("urls"),
        lhm.get("url"),
    ):
        if isinstance(value, list):
            values.extend(value)
        elif value is not None:
            values.append(value)
    values.extend(DEFAULT_LHM_SENSOR_URLS)

    normalized: list[str] = []
    if _lhm_last_good_url:
        normalized.append(_lhm_last_good_url)
    for value in values:
        url = _normalize_lhm_sensor_url(value)
        if url and url not in normalized:
            normalized.append(url)
    return normalized


def _normalize_lhm_sensor_url(value: Any) -> str | None:
    text = _empty_to_none(value)
    if text is None:
        return None
    if "://" not in text:
        text = f"http://{text}"
    parts = urlsplit(text)
    if not parts.netloc:
        return None
    path = parts.path.rstrip("/")
    if not path:
        path = "/data.json"
    elif not path.lower().endswith(".json"):
        path = f"{path}/data.json"
    return parts._replace(path=path, query="", fragment="").geturl()


def _lhm_sensor_snapshot_from_payload(payload: dict[str, Any]) -> dict[str, Any]:
    flat: dict[str, Any] = {}
    _flatten_lhm_payload(payload, "", flat)

    cpu_temp = None
    cpu_power = None
    cpu_vcore = None
    cpu_clock_average = None
    gpu_voltage = None
    gpu_temp = None
    gpu_power = None
    gpu_core_clock = None
    gpu_memory_clock = None
    gpu_hotspot = None
    motherboard_temp = None
    module_temperatures: dict[int, float] = {}
    disk_values: dict[str, dict[str, Any]] = {}
    disk_temperature_candidates: dict[str, tuple[int, float]] = {}

    for key, raw in flat.items():
        lower = key.lower()
        value = _parse_float(raw)
        if value is None:
            continue

        if lower.endswith("/voltages/vcore"):
            cpu_vcore = round(value, 3)
        if lower.endswith("/powers/package") and "gpu" not in lower:
            cpu_power = round(value, 1)
        if (
            value > 0
            and "/clocks/" in lower
            and lower.endswith("/cores (average)")
        ):
            cpu_clock_average = round(value, 1)
        if "/temperatures/" in lower and "core (tctl/tdie)" in lower:
            cpu_temp = round(value, 1)
        if lower.endswith("/temperatures/system #1") and _valid_temperature(value):
            motherboard_temp = round(value, 1)
        dimm_match = re.search(r"/temperatures/dimm #(\d+)$", lower)
        if dimm_match and _valid_temperature(value):
            module_temperatures[int(dimm_match.group(1))] = round(value, 1)

        if "nvidia" in lower and lower.endswith("/voltages/gpu core voltage"):
            gpu_voltage = round(value, 3)
        elif "nvidia" in lower and lower.endswith("/powers/gpu package"):
            gpu_power = round(value, 1)
        elif "nvidia" in lower and lower.endswith("/clocks/gpu core"):
            gpu_core_clock = round(value, 1)
        elif "nvidia" in lower and lower.endswith("/clocks/gpu memory"):
            gpu_memory_clock = round(value, 1)
        elif "nvidia" in lower and lower.endswith("/temperatures/gpu core") and _valid_temperature(value):
            gpu_temp = round(value, 1)
        elif (
            "nvidia" in lower
            and "/temperatures/" in lower
            and ("hot spot" in lower or "junction" in lower)
            and _valid_temperature(value)
        ):
            if gpu_hotspot is None or "hot spot" in lower:
                gpu_hotspot = round(value, 1)

        disk_field = _lhm_disk_field(key)
        if disk_field is None:
            continue
        model, field, priority = disk_field
        values = disk_values.setdefault(model, {"model": model})
        if field == "temperature_celsius":
            if not _valid_temperature(value):
                continue
            candidate = disk_temperature_candidates.get(model)
            if candidate is None or priority < candidate[0]:
                disk_temperature_candidates[model] = (priority, round(value, 1))
        elif field in {"used_percent", "activity_percent"} and 0 <= value <= 100:
            values[field] = round(value, 1)
        elif field == "total_space_gb" and value > 0:
            values[field] = round(value, 1)

    for model, (_, temperature) in disk_temperature_candidates.items():
        disk_values.setdefault(model, {"model": model})["temperature_celsius"] = temperature

    return {
        "cpu_temperature_celsius": cpu_temp,
        "cpu_power_watts": cpu_power,
        "cpu_core_voltage": cpu_vcore,
        "cpu_clock_mhz": cpu_clock_average,
        "gpu_core_voltage": gpu_voltage,
        "gpu_temperature_celsius": gpu_temp,
        "gpu_power_watts": gpu_power,
        "gpu_core_clock_mhz": gpu_core_clock,
        "gpu_memory_clock_mhz": gpu_memory_clock,
        "gpu_hotspot_temperature_celsius": gpu_hotspot,
        "motherboard_temperature_celsius": motherboard_temp,
        "module_temperatures_celsius": [
            module_temperatures[index] for index in sorted(module_temperatures)
        ],
        "disk_sensors": [
            disk_values[model] for model in sorted(disk_values, key=str.casefold)
        ],
        "source": "lhm",
        "status": "live",
    }


def _valid_temperature(value: float) -> bool:
    return 0.0 <= value <= 125.0


def _lhm_disk_field(path: str) -> tuple[str, str, int] | None:
    parts = [part.strip() for part in path.split("/") if part.strip()]
    if len(parts) < 3:
        return None
    category_index = next(
        (
            index
            for index, part in enumerate(parts)
            if part.casefold() in {"temperatures", "load", "data"}
        ),
        None,
    )
    if category_index is None or category_index < 1 or category_index >= len(parts) - 1:
        return None
    model = parts[category_index - 1]
    category = parts[category_index].casefold()
    leaf = parts[-1].casefold()

    if category == "temperatures":
        if leaf in {"composite", "composite temperature"}:
            return model, "temperature_celsius", 0
        if leaf == "temperature":
            return model, "temperature_celsius", 1
        if re.fullmatch(r"temperature #\d+", leaf):
            return model, "temperature_celsius", 2
    elif category == "load":
        if leaf == "used space":
            return model, "used_percent", 0
        if leaf == "total activity":
            return model, "activity_percent", 0
    elif category == "data" and leaf == "total space":
        return model, "total_space_gb", 0
    return None


def _flatten_lhm_payload(node: Any, path: str, out: dict[str, Any]) -> None:
    if not isinstance(node, dict):
        return
    text = _empty_to_none(node.get("Text")) or ""
    current = f"{path}/{text}" if text else path
    value = _empty_to_none(node.get("Value"))
    if value is not None:
        out[current] = value
    for child in node.get("Children") or []:
        _flatten_lhm_payload(child, current, out)


def _merge_lhm_sensors(snapshot: dict[str, Any], sensors: dict[str, Any]) -> None:
    if not sensors or sensors.get("status") in {"connecting", "unavailable"}:
        return
    source_suffix = "lhm_stale" if sensors.get("status") == "stale" else "lhm"

    cpu = snapshot.get("cpu")
    if isinstance(cpu, dict):
        _set_if_not_none(cpu, "temperature_celsius", sensors.get("cpu_temperature_celsius"))
        _set_if_not_none(cpu, "power_watts", sensors.get("cpu_power_watts"))
        _set_if_not_none(cpu, "core_voltage", sensors.get("cpu_core_voltage"))
        cpu_clock_mhz = sensors.get("cpu_clock_mhz")
        _set_if_not_none(cpu, "clock_mhz", cpu_clock_mhz)
        if cpu_clock_mhz is not None:
            cpu["clock_ghz"] = _mhz_to_ghz(cpu_clock_mhz)
        if any(cpu.get(key) is not None for key in ("temperature_celsius", "power_watts", "core_voltage", "clock_mhz")):
            cpu["source"] = _append_source(cpu.get("source"), source_suffix)

    gpu = snapshot.get("gpu")
    if isinstance(gpu, dict):
        _set_if_not_none(gpu, "core_voltage", sensors.get("gpu_core_voltage"))
        gpu_temperature = sensors.get("gpu_temperature_celsius")
        _set_if_not_none(gpu, "temperature_c", gpu_temperature)
        _set_if_not_none(gpu, "temperature_celsius", gpu_temperature)
        _set_if_not_none(gpu, "power_watts", sensors.get("gpu_power_watts"))
        gpu_core_clock = sensors.get("gpu_core_clock_mhz")
        _set_if_not_none(gpu, "core_clock_mhz", gpu_core_clock)
        if gpu_core_clock is not None:
            gpu["core_clock_ghz"] = _mhz_to_ghz(gpu_core_clock)
        gpu_memory_clock = sensors.get("gpu_memory_clock_mhz")
        _set_if_not_none(gpu, "memory_clock_mhz", gpu_memory_clock)
        _set_if_not_none(gpu, "mem_clock_mhz", gpu_memory_clock)
        if gpu_memory_clock is not None:
            gpu["memory_clock_ghz"] = _mhz_to_ghz(gpu_memory_clock)
        _set_if_not_none(
            gpu,
            "hotspot_temperature_celsius",
            sensors.get("gpu_hotspot_temperature_celsius"),
        )
        if any(
            sensors.get(key) is not None
            for key in (
                "gpu_core_voltage",
                "gpu_temperature_celsius",
                "gpu_power_watts",
                "gpu_core_clock_mhz",
                "gpu_memory_clock_mhz",
            )
        ):
            gpu["source"] = _append_source(gpu.get("source"), source_suffix)

    memory = snapshot.get("memory")
    if isinstance(memory, dict):
        motherboard_temperature = sensors.get("motherboard_temperature_celsius")
        module_temperatures = sensors.get("module_temperatures_celsius")
        _set_if_not_none(
            memory,
            "motherboard_temperature_celsius",
            motherboard_temperature,
        )
        if isinstance(module_temperatures, list):
            memory["module_temperatures_celsius"] = list(module_temperatures)
        if motherboard_temperature is not None or module_temperatures:
            memory["source"] = _append_source(memory.get("source"), source_suffix)


def _set_if_not_none(target: dict[str, Any], key: str, value: Any) -> None:
    if value is not None:
        target[key] = value


def _append_source(source: Any, suffix: str) -> str:
    text = _empty_to_none(source)
    if text is None or text == "fallback":
        return suffix
    if suffix in text.split("+"):
        return text
    return f"{text}+{suffix}"


def _configured_refresh_interval_seconds() -> float | None:
    config = _load_config()
    for section_name, key in (("metrics", "pollMs"), ("screen", "dataRefreshMs")):
        section = config.get(section_name)
        if not isinstance(section, dict):
            continue
        value = _parse_float(section.get(key))
        if value is not None and value > 0:
            return round(value / 1000.0, 3)
    return None


class _PdhFmtCounterValueUnion(ctypes.Union):
    _fields_ = [
        ("long_value", ctypes.c_long),
        ("double_value", ctypes.c_double),
        ("large_value", ctypes.c_longlong),
        ("ansi_string_value", ctypes.c_char_p),
        ("wide_string_value", ctypes.c_wchar_p),
    ]


class _PdhFmtCounterValue(ctypes.Structure):
    _anonymous_ = ("value",)
    _fields_ = [
        ("status", wintypes.DWORD),
        ("value", _PdhFmtCounterValueUnion),
    ]


class WindowsPdhPercentSampler:
    PDH_FMT_DOUBLE = 0x00000200
    COUNTER_PATH = ""

    def __init__(
        self,
        read_value: Callable[[], float | None] | None = None,
    ):
        self._read_value = read_value
        self._lock = threading.Lock()
        self._pdh: Any = None
        self._query = ctypes.c_void_p()
        self._counter = ctypes.c_void_p()
        self._initialized = False
        self._baseline_at = None

    def sample(self) -> float | None:
        try:
            value = (
                self._read_value()
                if self._read_value is not None
                else self._sample_windows_counter()
            )
        except Exception:
            return None
        if value is None:
            return None
        try:
            parsed = float(value)
        except (TypeError, ValueError):
            return None
        if not math.isfinite(parsed):
            return None
        return round(max(0.0, min(100.0, parsed)), 3)

    def _sample_windows_counter(self) -> float | None:
        if os.name != "nt":
            return None

        with self._lock:
            if not self._initialized:
                if not self._initialize_windows_counter():
                    return None
                # PDH rate counters require a baseline collection.
                self._baseline_at = time.monotonic()
                return None

            if self._pdh.PdhCollectQueryData(self._query) != 0:
                self._baseline_at = None
                return None
            previous, self._baseline_at = self._baseline_at, time.monotonic()
            if previous is None or self._baseline_at - previous > SNAPSHOT_MAX_AGE_SECONDS:
                return None
            value_type = wintypes.DWORD()
            formatted = _PdhFmtCounterValue()
            status = self._pdh.PdhGetFormattedCounterValue(
                self._counter,
                self.PDH_FMT_DOUBLE,
                ctypes.byref(value_type),
                ctypes.byref(formatted),
            )
            if status != 0 or formatted.status != 0:
                return None
            return float(formatted.double_value)

    def _initialize_windows_counter(self) -> bool:
        try:
            pdh = ctypes.WinDLL("pdh", use_last_error=True)
            pdh.PdhOpenQueryW.argtypes = [
                wintypes.LPCWSTR,
                ctypes.c_size_t,
                ctypes.POINTER(ctypes.c_void_p),
            ]
            pdh.PdhOpenQueryW.restype = ctypes.c_long
            pdh.PdhAddEnglishCounterW.argtypes = [
                ctypes.c_void_p,
                wintypes.LPCWSTR,
                ctypes.c_size_t,
                ctypes.POINTER(ctypes.c_void_p),
            ]
            pdh.PdhAddEnglishCounterW.restype = ctypes.c_long
            pdh.PdhCollectQueryData.argtypes = [ctypes.c_void_p]
            pdh.PdhCollectQueryData.restype = ctypes.c_long
            pdh.PdhGetFormattedCounterValue.argtypes = [
                ctypes.c_void_p,
                wintypes.DWORD,
                ctypes.POINTER(wintypes.DWORD),
                ctypes.POINTER(_PdhFmtCounterValue),
            ]
            pdh.PdhGetFormattedCounterValue.restype = ctypes.c_long
            pdh.PdhCloseQuery.argtypes = [ctypes.c_void_p]
            pdh.PdhCloseQuery.restype = ctypes.c_long

            query = ctypes.c_void_p()
            counter = ctypes.c_void_p()
            if pdh.PdhOpenQueryW(None, 0, ctypes.byref(query)) != 0:
                return False
            if (
                pdh.PdhAddEnglishCounterW(
                    query,
                    self.COUNTER_PATH,
                    0,
                    ctypes.byref(counter),
                )
                != 0
            ):
                pdh.PdhCloseQuery(query)
                return False
            if pdh.PdhCollectQueryData(query) != 0:
                pdh.PdhCloseQuery(query)
                return False
        except Exception:
            return False

        self._pdh = pdh
        self._query = query
        self._counter = counter
        self._initialized = True
        return True

    def close(self) -> None:
        with self._lock:
            if self._pdh is not None and self._query:
                try:
                    self._pdh.PdhCloseQuery(self._query)
                except Exception:
                    pass
            self._pdh = None
            self._query = ctypes.c_void_p()
            self._counter = ctypes.c_void_p()
            self._initialized = False


class WindowsDpcTimeSampler(WindowsPdhPercentSampler):
    COUNTER_PATH = r"\Processor Information(_Total)\% DPC Time"

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._observation_lock = threading.Lock()

    def sample_observation(self) -> dict[str, Any]:
        with self._observation_lock:
            value = super().sample()
            return {"dpc_usage_percent": value,
                    "observed_at_unix": time.time() if value is not None else None,
                    "status": "live" if value is not None else "unavailable"}

    def sample(self) -> float | None:
        return self.sample_observation()["dpc_usage_percent"]


class WindowsProcessorUtilitySampler(WindowsPdhPercentSampler):
    COUNTER_PATH = r"\Processor Information(_Total)\% Processor Utility"


_DPC_TIME_SAMPLER = WindowsDpcTimeSampler()
_CPU_UTILITY_SAMPLER = WindowsProcessorUtilitySampler()


def read_cpu_snapshot() -> dict[str, Any]:
    try:
        utility_percent = _CPU_UTILITY_SAMPLER.sample()
    except Exception:
        utility_percent = None

    if utility_percent is not None:
        _append_history(_cpu_history, utility_percent)
        return _cpu_snapshot(
            source="pdh_processor_utility",
            usage_percent=utility_percent,
            clock_mhz=None,
        )

    try:
        usage_percent = _CPU_SAMPLER.sample()
        if usage_percent is None and _CPU_SAMPLER.has_baseline:
            time.sleep(CPU_INITIAL_SAMPLE_WAIT_SECONDS)
            usage_percent = _CPU_SAMPLER.sample()
    except Exception:
        usage_percent = None

    if usage_percent is None:
        psutil_snapshot = _read_cpu_snapshot_psutil()
        return psutil_snapshot or _fallback_cpu_snapshot()

    _append_history(_cpu_history, usage_percent)
    return _cpu_snapshot(
        source="win32_getsystemtimes",
        usage_percent=usage_percent,
        clock_mhz=None,
    )


def read_gpu_snapshot() -> dict[str, Any]:
    global _gpu_cache_expires_at, _gpu_cache_value, _gpu_last_good_at, _gpu_last_good_value

    now = time.monotonic()
    if _gpu_cache_value is not None and now < _gpu_cache_expires_at:
        return dict(_gpu_cache_value)

    snapshot = _read_gpu_snapshot_nvml()
    if snapshot is None:
        snapshot = _read_gpu_snapshot_nvidia_smi()
    if snapshot is None:
        if _gpu_last_good_value is not None and now - _gpu_last_good_at <= GPU_LAST_GOOD_MAX_AGE_SECONDS:
            snapshot = dict(_gpu_last_good_value)
            source = str(snapshot.get("source") or "gpu").removesuffix("+stale")
            snapshot["source"] = source + "+stale"
            snapshot["status"] = "stale"
        else:
            snapshot = _fallback_gpu_snapshot()
    else:
        _gpu_last_good_value = dict(snapshot)
        _gpu_last_good_at = now

    ttl = (
        GPU_FAILURE_CACHE_TTL_SECONDS
        if snapshot["source"] == "fallback"
        else GPU_CACHE_TTL_SECONDS
    )
    _gpu_cache_value = dict(snapshot)
    _gpu_cache_expires_at = now + ttl
    return snapshot


def _gpu_with_age(value, age, *, refresh_late=False):
    if age > GPU_LAST_GOOD_MAX_AGE_SECONDS:
        value = dict(empty_snapshot()["gpu"], status="stale")
    elif (refresh_late or age > SNAPSHOT_MAX_AGE_SECONDS) and not _has_stale_reading(value):
        value = dict(value, source=str(value.get("source") or "gpu") + "+stale", status="stale")
    return dict(value, sample_age_seconds=round(max(age, 0.0), 3))


class GpuSnapshotPublisher:
    """At most one slow GPU read; other metrics and HTTP requests never queue behind it."""
    def __init__(self, sample: Callable[[], dict[str, Any]], now: Callable[[], float] = time.monotonic):
        self._sample, self._now = sample, now
        self._lock = threading.Lock()
        self._running = False
        self._value: dict[str, Any] | None = None
        self._completed_at = 0.0
        self._sampled_at = None

    def read(self) -> dict[str, Any]:
        with self._lock:
            now = self._now()
            since_refresh = now - self._completed_at
            if not self._running and (self._value is None or since_refresh >= GPU_CACHE_TTL_SECONDS):
                self._running = True
                threading.Thread(target=self._refresh, name="turzx-gpu-sampler", daemon=True).start()
            if self._sampled_at is None:
                status = "warming" if self._value is None else "stale"
                return dict(empty_snapshot()["gpu"], status=status, sample_age_seconds=None)
            # The previous sample is still valid while the next scheduled read
            # gets one collector tick to complete. Explicit probe errors stay stale.
            late = since_refresh > GPU_CACHE_TTL_SECONDS + SNAPSHOT_INTERVAL_SECONDS
            return _gpu_with_age(self._value, now - self._sampled_at, refresh_late=late)

    def _refresh(self) -> None:
        started = self._now()
        try:
            value = self._sample()
        except Exception:
            value = _fallback_gpu_snapshot()
        with self._lock:
            self._value = dict(value)
            # A failed probe may return the last good reading. Only advance the retry clock.
            if not _has_stale_reading(value):
                self._sampled_at = started
            self._completed_at = self._now()
            self._running = False


_gpu_publisher: GpuSnapshotPublisher | None = None


def read_gpu_snapshot_background() -> dict[str, Any]:
    global _gpu_publisher
    # build_snapshot serializes creation and history; the publisher serializes its own reader.
    if _gpu_publisher is None:
        _gpu_publisher = GpuSnapshotPublisher(read_gpu_snapshot)
    return _gpu_publisher.read()


class CpuUsageSampler:
    def __init__(self, read_times: Callable[[], tuple[int, int, int] | None] | None = None):
        self._read_times = read_times or _read_windows_cpu_times
        self._last = self._safe_read_times()
        self._last_at = time.monotonic()

    @property
    def has_baseline(self) -> bool:
        return self._last is not None

    def sample(self) -> float | None:
        current = self._safe_read_times()
        previous, self._last = self._last, current
        previous_at, self._last_at = self._last_at, time.monotonic()
        if current is None or previous is None or self._last_at - previous_at > SNAPSHOT_MAX_AGE_SECONDS:
            return None

        idle_delta = current[0] - previous[0]
        kernel_delta = current[1] - previous[1]
        user_delta = current[2] - previous[2]
        total_delta = kernel_delta + user_delta
        if total_delta <= 0 or min(idle_delta, kernel_delta, user_delta) < 0:
            return None

        busy_delta = max(total_delta - idle_delta, 0)
        usage = min(max((busy_delta / total_delta) * 100.0, 0.0), 100.0)
        return round(usage, 1)

    def _safe_read_times(self) -> tuple[int, int, int] | None:
        try:
            return self._read_times()
        except Exception:
            return None


def _read_windows_cpu_times() -> tuple[int, int, int] | None:
    if os.name != "nt":
        return None

    class FILETIME(ctypes.Structure):
        _fields_ = [
            ("dwLowDateTime", wintypes.DWORD),
            ("dwHighDateTime", wintypes.DWORD),
        ]

    idle = FILETIME()
    kernel = FILETIME()
    user = FILETIME()
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetSystemTimes.argtypes = [
        ctypes.POINTER(FILETIME),
        ctypes.POINTER(FILETIME),
        ctypes.POINTER(FILETIME),
    ]
    kernel32.GetSystemTimes.restype = wintypes.BOOL

    if not kernel32.GetSystemTimes(
        ctypes.byref(idle),
        ctypes.byref(kernel),
        ctypes.byref(user),
    ):
        return None

    return (
        _filetime_to_int(idle),
        _filetime_to_int(kernel),
        _filetime_to_int(user),
    )


def _filetime_to_int(value: Any) -> int:
    return (int(value.dwHighDateTime) << 32) | int(value.dwLowDateTime)


def _fallback_cpu_snapshot() -> dict[str, Any]:
    return _cpu_snapshot(
        source="fallback",
        usage_percent=None,
        clock_mhz=None,
    )


def _read_cpu_snapshot_psutil() -> dict[str, Any] | None:
    psutil = _optional_import("psutil")
    if psutil is None:
        return None

    try:
        # This fallback can go unused for hours. Measure a new interval.
        usage_percent = _round_float_or_none(psutil.cpu_percent(interval=CPU_INITIAL_SAMPLE_WAIT_SECONDS))
    except Exception:
        usage_percent = None

    if usage_percent is None:
        return None

    if usage_percent is not None:
        _append_history(_cpu_history, usage_percent)
    return _cpu_snapshot(
        source="psutil",
        usage_percent=usage_percent,
        clock_mhz=None,
    )


def _cpu_snapshot(
    *,
    source: str,
    usage_percent: Any,
    clock_mhz: Any,
) -> dict[str, Any]:
    usage_value = _round_float_or_none(usage_percent)
    clock_value = _round_float_or_none(clock_mhz)
    return {
        "model": _read_cpu_model(),
        "usage_percent": usage_value,
        "temperature_celsius": None,
        "power_watts": None,
        "clock_ghz": _mhz_to_ghz(clock_value),
        "clock_mhz": clock_value,
        "core_voltage": None,
        "load_history_percent": list(_cpu_history),
        "logical_count": os.cpu_count(),
        "status": _load_status(usage_value),
        "source": source,
    }


def _read_gpu_snapshot_nvml() -> dict[str, Any] | None:
    pynvml = _optional_import("pynvml")
    if pynvml is None:
        return None

    initialized = False
    try:
        pynvml.nvmlInit()
        initialized = True
        if pynvml.nvmlDeviceGetCount() < 1:
            return None

        handle = pynvml.nvmlDeviceGetHandleByIndex(0)
        utilization = _safe_nvml_value(
            lambda: pynvml.nvmlDeviceGetUtilizationRates(handle)
        )
        usage_percent = getattr(utilization, "gpu", None) if utilization else None
        name = _decode_text(_safe_nvml_value(lambda: pynvml.nvmlDeviceGetName(handle)))
        temperature_c = _safe_nvml_value(
            lambda: pynvml.nvmlDeviceGetTemperature(
                handle,
                pynvml.NVML_TEMPERATURE_GPU,
            )
        )
        core_clock_mhz = _safe_nvml_value(
            lambda: pynvml.nvmlDeviceGetClockInfo(
                handle,
                pynvml.NVML_CLOCK_GRAPHICS,
            )
        )
        mem_clock_mhz = _safe_nvml_value(
            lambda: pynvml.nvmlDeviceGetClockInfo(
                handle,
                pynvml.NVML_CLOCK_MEM,
            )
        )
        power_mw = _safe_nvml_value(lambda: pynvml.nvmlDeviceGetPowerUsage(handle))
        memory_info = _safe_nvml_value(lambda: pynvml.nvmlDeviceGetMemoryInfo(handle))

        return _gpu_snapshot(
            source="nvml",
            name=name,
            usage_percent=usage_percent,
            temperature_c=temperature_c,
            power_watts=_mw_to_watts(power_mw),
            core_clock_mhz=core_clock_mhz,
            memory_clock_mhz=mem_clock_mhz,
            vram_used_gb=_bytes_to_gb(int(memory_info.used)) if memory_info else None,
            vram_total_gb=_bytes_to_gb(int(memory_info.total)) if memory_info else None,
        )
    except Exception:
        return None
    finally:
        if initialized:
            _safe_nvml_value(pynvml.nvmlShutdown)


def _safe_nvml_value(read_value: Callable[[], Any]) -> Any:
    try:
        return read_value()
    except Exception:
        return None


def _read_gpu_snapshot_nvidia_smi() -> dict[str, Any] | None:
    if shutil.which("nvidia-smi") is None:
        return None

    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        result = subprocess.run(
            [
                "nvidia-smi",
                "--query-gpu=name,utilization.gpu,temperature.gpu,"
                "power.draw,clocks.current.graphics,clocks.current.memory,"
                "memory.used,memory.total",
                "--format=csv,noheader,nounits",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=NVIDIA_SMI_TIMEOUT_SECONDS,
            creationflags=creationflags,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None

    if result.returncode != 0:
        return None

    return _parse_nvidia_smi_csv(result.stdout)


def _parse_nvidia_smi_csv(output: str) -> dict[str, Any] | None:
    for row in csv.reader(output.splitlines()):
        if not row or not any(cell.strip() for cell in row):
            continue
        if len(row) < 5:
            return None

        return _gpu_snapshot(
            source="nvidia-smi",
            name=_empty_to_none(row[0]),
            usage_percent=_parse_float(row[1]),
            temperature_c=_parse_float(row[2]),
            power_watts=_parse_float(row[3]) if len(row) >= 8 else None,
            core_clock_mhz=_parse_float(row[4] if len(row) >= 8 else row[3]),
            memory_clock_mhz=_parse_float(row[5] if len(row) >= 8 else row[4]),
            vram_used_gb=_mib_to_gb(_parse_float(row[6])) if len(row) >= 8 else None,
            vram_total_gb=_mib_to_gb(_parse_float(row[7])) if len(row) >= 8 else None,
        )

    return None


def _gpu_snapshot(
    *,
    source: str,
    name: str | None,
    usage_percent: Any,
    temperature_c: Any,
    power_watts: Any,
    core_clock_mhz: Any,
    memory_clock_mhz: Any,
    vram_used_gb: Any,
    vram_total_gb: Any,
) -> dict[str, Any]:
    usage_value = _round_float_or_none(usage_percent)
    _append_history(_gpu_history, usage_value)
    temp_value = _round_float_or_none(temperature_c)
    core_clock_value = _round_float_or_none(core_clock_mhz)
    memory_clock_value = _round_float_or_none(memory_clock_mhz)
    return {
        "model": name,
        "usage_percent": usage_value,
        "temperature_c": temp_value,
        "temperature_celsius": temp_value,
        "name": name,
        "power_watts": _round_float2_or_none(power_watts),
        "core_voltage": None,
        "core_clock_mhz": core_clock_value,
        "core_clock_ghz": _mhz_to_ghz(core_clock_value),
        "memory_clock_mhz": memory_clock_value,
        "memory_clock_ghz": _mhz_to_ghz(memory_clock_value),
        "mem_clock_mhz": memory_clock_value,
        "vram_used_gb": _round_float2_or_none(vram_used_gb),
        "vram_total_gb": _round_float2_or_none(vram_total_gb),
        "load_history_percent": list(_gpu_history),
        "status": _load_status(usage_value),
        "source": source,
    }


def _fallback_gpu_snapshot() -> dict[str, Any]:
    return _gpu_snapshot(
        source="fallback",
        name=None,
        usage_percent=None,
        temperature_c=None,
        power_watts=None,
        core_clock_mhz=None,
        memory_clock_mhz=None,
        vram_used_gb=None,
        vram_total_gb=None,
    )


def _optional_import(name: str) -> Any:
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", FutureWarning)
            return importlib.import_module(name)
    except Exception:
        return None


_panel_history = _PanelHistory()


def _read_cpu_model() -> str | None:
    if os.name == "nt":
        try:
            import winreg

            with winreg.OpenKey(
                winreg.HKEY_LOCAL_MACHINE,
                r"HARDWARE\DESCRIPTION\System\CentralProcessor\0",
            ) as key:
                value, _ = winreg.QueryValueEx(key, "ProcessorNameString")
                return _empty_to_none(value)
        except Exception:
            pass

    return _empty_to_none(platform.processor())


def _merge_gpu_vram_into_memory(snapshot: dict[str, Any]) -> None:
    memory = snapshot.get("memory")
    gpu = snapshot.get("gpu")
    if not isinstance(memory, dict) or not isinstance(gpu, dict):
        return

    used = _round_float2_or_none(gpu.get("vram_used_gb"))
    total = _round_float2_or_none(gpu.get("vram_total_gb"))
    memory["vram_used_gb"] = used
    memory["vram_total_gb"] = total
    memory["vram_usage_percent"] = (
        round((used / total) * 100.0, 1)
        if used is not None and total not in (None, 0)
        else None
    )


def _append_history(history: deque[float], value: float | None) -> None:
    if value is not None:
        history.append(float(value))


def _mhz_to_ghz(value: float | None) -> float | None:
    return round(value / 1000.0, 3) if value is not None else None


def _mw_to_watts(value: Any) -> float | None:
    parsed = _parse_float(value)
    return round(parsed / 1000.0, 2) if parsed is not None else None


def _mib_to_gb(value: float | None) -> float | None:
    return round(value / 1024.0, 2) if value is not None else None


def _reset_gpu_cache_for_tests() -> None:
    global _gpu_cache_expires_at, _gpu_cache_value, _gpu_last_good_at, _gpu_last_good_value
    _gpu_cache_value = None
    _gpu_cache_expires_at = 0.0
    _gpu_last_good_value = None
    _gpu_last_good_at = 0.0


def _load_status(usage_percent: float | None) -> str:
    if usage_percent is None or usage_percent < 30.0:
        return "idle"
    if usage_percent < 85.0:
        return "active"
    return "busy"


def _decode_text(value: Any) -> str | None:
    if isinstance(value, bytes):
        value = value.decode("utf-8", errors="replace")
    return _empty_to_none(value)


def _empty_to_none(value: Any) -> str | None:
    if value is None:
        return None
    text = str(value).strip()
    if not text or text.upper() in {"N/A", "[N/A]", "[NOT SUPPORTED]"}:
        return None
    return text


def _parse_float(value: Any) -> float | None:
    text = _empty_to_none(value)
    if text is None:
        return None
    for suffix in ("%", "MHz", "C"):
        if text.endswith(suffix):
            text = text[: -len(suffix)].strip()
    match = re.search(r"[-+]?[0-9]+(?:[.,][0-9]+)?", text)
    if match:
        text = match.group(0).replace(",", ".")
    try:
        number = float(text)
    except ValueError:
        return None
    return number if math.isfinite(number) else None


def _round_float_or_none(value: Any) -> float | None:
    parsed = _parse_float(value)
    return round(parsed, 1) if parsed is not None else None


def _round_float2_or_none(value: Any) -> float | None:
    parsed = _parse_float(value)
    return round(parsed, 2) if parsed is not None else None


def _positive_float_or_none(value: Any) -> float | None:
    parsed = _parse_float(value)
    return parsed if parsed is not None and parsed > 0 else None


def _round_int_or_none(value: Any) -> int | None:
    parsed = _parse_float(value)
    return int(round(parsed)) if parsed is not None else None


_CPU_SAMPLER = CpuUsageSampler()


def read_timeaudit_latest_snapshot() -> dict[str, Any]:
    if not TIMEAUDIT_DSN:
        return {
            "_status": "disabled",
            "_detail": "TIMEAUDIT_DSN 未配置",
        }

    now = time.monotonic()
    with _timeaudit_cache_lock:
        if _timeaudit_cache_value is not None and now < _timeaudit_cache_expires_at:
            return dict(_timeaudit_cache_value)

        stale = (
            dict(_timeaudit_cache_value)
            if _timeaudit_cache_value is not None
            else {
                "_status": "connecting",
                "_detail": "正在连接 TimeAudit",
            }
        )
        _start_timeaudit_refresh_locked()
        return stale


def _start_timeaudit_refresh_locked() -> None:
    global _timeaudit_refreshing

    if _timeaudit_refreshing:
        return
    _timeaudit_refreshing = True
    if runner := getattr(_timeaudit_worker, "runner", None):
        _timeaudit_worker.task = runner.get_loop().create_task(_refresh_timeaudit_async())
        return
    thread = threading.Thread(target=_refresh_timeaudit_cache, daemon=True)
    thread.start()


def _refresh_timeaudit_cache() -> None:
    asyncio.run(_refresh_timeaudit_async())


async def _refresh_timeaudit_async() -> None:
    global _timeaudit_cache_expires_at, _timeaudit_cache_value, _timeaudit_refreshing

    snapshot: dict[str, Any]
    try:
        snapshot = await _read_timeaudit_latest_snapshot_async()
    except asyncio.CancelledError:
        with _timeaudit_cache_lock:
            _timeaudit_refreshing = False
        raise
    except Exception as exc:
        snapshot = {
            "_status": "error",
            "_detail": type(exc).__name__,
        }

    with _timeaudit_cache_lock:
        if (
            snapshot.get("_status") == "error"
            and isinstance(_timeaudit_cache_value, dict)
            and _timeaudit_cache_value.get("timestamp") is not None
        ):
            preserved = dict(_timeaudit_cache_value)
            preserved["_refresh_error"] = snapshot.get("_detail")
            _timeaudit_cache_value = preserved
        else:
            _timeaudit_cache_value = dict(snapshot)
        _timeaudit_cache_expires_at = time.monotonic() + TIMEAUDIT_CACHE_TTL_SECONDS
        _timeaudit_refreshing = False


def _reset_timeaudit_cache_for_tests() -> None:
    global _timeaudit_cache_expires_at, _timeaudit_cache_value, _timeaudit_refreshing

    with _timeaudit_cache_lock:
        _timeaudit_cache_value = None
        _timeaudit_cache_expires_at = 0.0
        _timeaudit_refreshing = False


_TIMEAUDIT_LATEST = """
    SELECT h.timestamp, now() AS read_at,
           h.measurement_quality -> 'frame_source' -> 'foreground_match' AS frame_match,
           h.measurement_quality -> 'frame_source' ->> 'exe' AS frame_exe,
           h.measurement_quality -> 'frame_source' ->> 'pid' AS frame_pid,
           h.measurement_quality ? 'game_displayed_fps' AS game_sample,
           (h.measurement_quality->'game_frame_histogram'->>'end')::timestamptz AS frame_at,
           public.frame_rate(h.measurement_quality, h.average_fps, h.fps_capture_status,
                             h.current_fps, h.frametime_jitter) AS current_fps,
           CASE WHEN h.measurement_quality ? 'game_displayed_fps'
                THEN (h.measurement_quality->>'game_fps_10s')::float8
                ELSE public.frame_window(h.measurement_quality, h.average_fps, h.fps_capture_status,
                                         h.current_fps, h.frametime_jitter) END AS average_fps,
           h.one_percent_low_fps, h.fps_capture_status, h.fps_capture_detail
    FROM public.fact_system_hardware AS h
    ORDER BY timestamp DESC
    LIMIT 1
"""

_TIMEAUDIT_HISTORY = """
    SELECT p.timestamp, public.frame_peak_ms(p.measurement_quality, p.frametime_ms),
           p.measurement_quality->'frame_source'->>'pid' = $3
           AND p.measurement_quality->'frame_source'->>'foreground_match' = ($4::jsonb #>> '{}')
    FROM public.fact_system_hardware AS p
    WHERE p.timestamp > $1::timestamptz - interval '60 seconds' AND p.timestamp <= $2
    ORDER BY p.timestamp DESC
"""


async def _query_timeaudit(conn) -> dict[str, Any]:
    row = await conn.fetchrow(_TIMEAUDIT_LATEST)
    if not row:
        return {"_status": "idle", "_detail": "TimeAudit 尚无硬件样本"}
    result = dict(row)
    match = result.pop("frame_match", None)
    exe = (result.pop("frame_exe", None) or "").lower()
    result["frame_origin"] = (
        "前台画面" if match == "true" else
        "归属未知" if match != "false" else
        "后台壁纸" if exe in {"wallpaper32.exe", "wallpaper64.exe"} else "后台画面"
    )
    result["_status"] = "ok"
    # Use the same eligibility and focus checks as publication, on a disposable
    # copy. Publication still checks the live mapping again after any focus change.
    if result.get("frame_pid") is not None and match is not None:
        fps = _fps_from_timeaudit(result)
        if fps["status"] in {"idle", "stale"}:
            return result
        _align_displayed_fps(fps, {})
        if fps["status"] == "active" and "_frame_samples" in fps:
            # Anchor both ends to the first read, even if another batch just landed.
            result["frame_samples"] = await conn.fetch(
                _TIMEAUDIT_HISTORY, result["read_at"], result["timestamp"], result["frame_pid"], match
            )
    return result


async def _close_timeaudit(conn) -> None:
    # asyncpg opens a second connection to cancel a timed-out command. Immediate
    # terminate() can strand its TLS handshake Future before it is awaited.
    await asyncio.wait_for(conn.close(), timeout=TIMEAUDIT_CLOSE_TIMEOUT_SECONDS)


async def _read_timeaudit_latest_snapshot_async() -> dict[str, Any]:
    if not TIMEAUDIT_DSN:
        return {
            "_status": "disabled",
            "_detail": "TIMEAUDIT_DSN 未配置",
        }

    asyncpg = _optional_import("asyncpg")
    if asyncpg is None:
        raise RuntimeError("asyncpg unavailable")

    reuse = getattr(_timeaudit_worker, "runner", None) is not None
    conn = getattr(_timeaudit_worker, "conn", None)
    phase = "建连"
    started = time.perf_counter()
    try:
        if conn is None or conn.is_closed():
            conn = await asyncpg.connect(
                TIMEAUDIT_DSN,
                timeout=TIMEAUDIT_CONNECT_TIMEOUT_SECONDS,
                command_timeout=TIMEAUDIT_QUERY_TIMEOUT_SECONDS,
            )
        phase = "查询"
        started = time.perf_counter()
        result = await asyncio.wait_for(_query_timeaudit(conn), timeout=TIMEAUDIT_QUERY_TIMEOUT_SECONDS)
        result["_query_ms"] = (time.perf_counter() - started) * 1000
        if reuse:
            _timeaudit_worker.conn = conn
            return result
    except (Exception, asyncio.CancelledError) as exc:
        elapsed = (time.perf_counter() - started) * 1000
        if isinstance(exc, TimeoutError):
            detail = f"TimeAudit {phase}超时（{elapsed:.1f} ms）"
        else:
            lost = isinstance(exc, ConnectionError) or str(getattr(exc, "sqlstate", "")).startswith("08")
            cause = f"{phase}时连接断开" if lost else f"{phase}失败"
            detail = f"TimeAudit {cause}（{type(exc).__name__}，{elapsed:.1f} ms）"
        _timeaudit_worker.conn = None
        if phase == "查询":
            try:
                await _close_timeaudit(conn)
            except Exception as close_error:
                detail += f"，关闭连接失败（{type(close_error).__name__}）"
        if isinstance(exc, asyncio.CancelledError):
            raise
        return {"_status": "error", "_detail": detail}
    try:
        await _close_timeaudit(conn)
    except Exception as exc:
        result["_close_error"] = f"TimeAudit 关闭连接失败（{type(exc).__name__}）"
    return result


_GAME_SAMPLE = struct.Struct("<IIdddd")


def _read_displayed_fps():
    """Read one completed TimeAudit sample, preserving its original measurement time."""
    import _winapi as win

    try:
        handle = win.OpenFileMapping(win.FILE_MAP_READ, False, "TimeAuditGameDisplayedFPS")
        try:
            view = win.MapViewOfFile(handle, win.FILE_MAP_READ, 0, 0, _GAME_SAMPLE.size + 4)
            try:
                sequence = ctypes.c_uint32.from_address(view + _GAME_SAMPLE.size)
                for _ in range(3):
                    before = sequence.value
                    if before & 1:
                        continue
                    data = ctypes.string_at(view, _GAME_SAMPLE.size)
                    if before == sequence.value:
                        break
                else:
                    return 0, None, None, None, None, None
            finally:
                win.UnmapViewOfFile(view)
        finally:
            win.CloseHandle(handle)
    except OSError:
        return None
    pid, tick, fps, end, average, low = _GAME_SAMPLE.unpack(data)
    if end:
        age = time.time() - end
    else:
        # The old writer supplied only the first 16 bytes.
        age = ((ctypes.windll.kernel32.GetTickCount() - tick) & 0xffffffff) / 1000
    current = fps if fps >= 0 and 0 <= age <= 1 else None
    return pid, current, age, end or None, average if end and average >= 0 else None, low if low > 0 else None


def _frame_history(fps, frames, now):
    # Recorded batch peaks, aligned to the current process and actual sample time.
    history = [None] * 60
    if fps.get("status") == "active":
        for stamp, value, same_source in frames:
            if not same_source:
                break
            age = int((now - stamp).total_seconds())
            if 0 <= age < 60 and value is not None and value > 0:
                history[59 - age] = max(history[59 - age] or 0, value)
    fps["frame_time_history_ms"] = history
    fps["max_frame_time_ms"] = max((v for v in history if v is not None), default=None)


def _align_displayed_fps(fps: dict[str, Any], app: dict[str, Any]) -> None:
    # Read at publication time. The database sampler can lag the overlay by several ticks.
    frame_pid = fps.pop("_frame_pid", None)
    game_sample = fps.pop("_game_sample", False)
    sampled_at = fps.pop("_frame_at", None)
    fps["is_foreground_game"] = None
    if os.name != "nt" or fps["status"] == "disabled":
        return
    live = _read_displayed_fps()
    pid, current, age, end, average, low = live or (0, None, None, None, None, None)
    foreground_row = fps.get("frame_origin") == "前台画面"
    if not (pid or game_sample or foreground_row):
        return
    user32 = ctypes.WinDLL("user32")
    user32.GetForegroundWindow.restype = wintypes.HWND
    foreground = wintypes.DWORD()
    user32.GetWindowThreadProcessId(wintypes.HWND(user32.GetForegroundWindow()), ctypes.byref(foreground))
    same_row = foreground_row and foreground.value and str(foreground.value) == frame_pid
    if app.get("process_id") != foreground.value:
        # Never label the previous window with a newly focused game's frame rate.
        app.clear()
        app.update(process_id=foreground.value or None, source="switching")
    if same_row and game_sample is not None:
        fps["is_foreground_game"] = bool(game_sample)
    live_game = pid and pid == foreground.value
    if live_game:
        # The mapping identifies the game even between batches. Only the rate
        # passed by _read_displayed_fps is fresh enough to publish.
        fps["is_foreground_game"] = True
    if (fps["is_foreground_game"] and (not live_game or current is None)
            and fps["status"] in {"error", "connecting", "stale"}):
        fps.pop("_frame_samples", None)
        fps.update(current=None, average=None, low_1_percent=None, frame_time_ms=None)
        return
    if live_game:
        if not same_row or fps["status"] == "stale" or current is None:
            fps.pop("_frame_samples", None)
            fps.update(average=None, low_1_percent=None, frame_time_ms=None)
        status = "active" if current is not None else "waiting_frames"
        fps.update(current=current, average=average if current is not None else None,
                   low_1_percent=low if current is not None else None, sampled_at=end,
                   frame_time_ms=round(1000 / current, 1) if current else None, source="timeaudit_overlay", status=status,
                   capture_status=status, capture_detail="game_displayed_fps",
                   frame_origin="前台画面", sample_age_seconds=age,
                   detail="前台游戏最近一秒帧率" if current is not None else "等待前台游戏出帧")
        return
    if game_sample and live is None and same_row:
        if sampled_at and fps["status"] == "active":
            age = time.time() - sampled_at.timestamp()
            if 0 <= age <= 1:
                fps.update(sample_age_seconds=age, sampled_at=sampled_at.timestamp())
                return
    if game_sample or (foreground_row and not same_row):
        fps.update(current=None, average=None, low_1_percent=None, frame_time_ms=None,
                   status="waiting_frames", frame_origin="归属未知", detail="等待当前前台画面的帧率")


def read_fps_snapshot() -> dict[str, Any]:
    return _fps_from_timeaudit(read_timeaudit_latest_snapshot())


def _fps_from_timeaudit(timeaudit: dict[str, Any]) -> dict[str, Any]:
    cache_status = (_empty_to_none(timeaudit.get("_status")) or "error").lower()
    capture_status = (
        _empty_to_none(timeaudit.get("fps_capture_status")) or ""
    ).lower()
    capture_detail = _empty_to_none(timeaudit.get("fps_capture_detail"))
    source = "disabled" if cache_status == "disabled" else "timeaudit_postgres"
    base = {
        "current": None,
        "average": None,
        "low_1_percent": None,
        "frame_time_ms": None,
        "status": cache_status,
        "source": source,
        "capture_status": capture_status or None,
        "capture_detail": capture_detail,
        "frame_origin": timeaudit.get("frame_origin") or "归属未知",
        "_frame_pid": timeaudit.get("frame_pid"),
        "_frame_samples": timeaudit.get("frame_samples", ()),
        "_game_sample": timeaudit.get("game_sample"),
        "_frame_at": timeaudit.get("frame_at") or timeaudit.get("timestamp"),
        "sample_age_seconds": None,
        "detail": _empty_to_none(timeaudit.get("_detail")),
    }
    if cache_status in {"disabled", "connecting", "error"}:
        if cache_status == "error":
            base["_read_issue"] = base["detail"]
        return base
    if cache_status == "idle" and timeaudit.get("timestamp") is None:
        return base

    sample_age = _sample_age_seconds(timeaudit.get("timestamp"))
    base["sample_age_seconds"] = sample_age
    if sample_age is None:
        base["status"] = "error"
        base["detail"] = "TimeAudit 样本缺少有效时间戳"
        return base

    current = _positive_float_or_none(timeaudit.get("current_fps"))
    average = _positive_float_or_none(timeaudit.get("average_fps"))
    if capture_status == "active":
        if timeaudit.get("current_fps") == 0:
            current = 0.0
        if timeaudit.get("average_fps") == 0:
            average = 0.0
    low_1_percent = _positive_float_or_none(timeaudit.get("one_percent_low_fps"))
    frame_time = round(1000 / current, 1) if current else None
    base.update(
        {
            "current": current,
            "average": average,
            "low_1_percent": low_1_percent,
            "frame_time_ms": frame_time,
        }
    )
    if sample_age > FPS_SAMPLE_FRESH_SECONDS:
        base["status"] = "stale"
    elif current is not None:
        base["status"] = "active"
        base["detail"] = "TimeAudit 帧采集正常"
    elif capture_status == "gated_idle":
        base["status"] = "idle"
        base["detail"] = "当前未检测到活跃渲染"
    elif capture_status == "starting":
        base["status"] = "connecting"
        base["detail"] = "TimeAudit 帧源正在启动并匹配前台帧"
    elif capture_status == "waiting_frames":
        base["status"] = "waiting_frames"
        base["detail"] = "TimeAudit 正在等与前台程序匹配的新帧"
    elif capture_status == "source_unavailable":
        base["status"] = "error"
        base["detail"] = "TimeAudit 的 GPU 渲染检测源不可用"
    elif capture_status == "error":
        base["status"] = "error"
        base["detail"] = "TimeAudit 帧采集器异常"
    elif capture_status == "active":
        base["status"] = "waiting_frames"
        base["detail"] = "等待完整的帧率采样"
    else:
        base["status"] = "error"
        base["detail"] = "TimeAudit 未提供帧采集健康状态"

    if base["status"] == "stale" or timeaudit.get("_refresh_error"):
        timestamp = timeaudit["timestamp"]
        reason = timeaudit.get("_refresh_error")
        if reason:
            if reason == "TimeoutError":
                reason = "TimeAudit 读取超时"
            state = "缓存样本已过期" if base["status"] == "stale" else "沿用缓存样本"
        else:
            age_at_read = _sample_age_seconds(timestamp, timeaudit.get("read_at"))
            state = "上游样本已过期" if age_at_read > FPS_SAMPLE_FRESH_SECONDS else "缓存样本已过期"
            query_ms = timeaudit.get("_query_ms")
            reason = "TimeAudit 查询成功" + (f"（{query_ms:.1f} ms）" if query_ms is not None else "")
        base["_read_issue"] = base["detail"] = f"{reason}，{state}（{sample_age:.1f}s，原时刻 {timestamp}）"
    if timeaudit.get("_close_error"):
        base["_read_issue"] = base["detail"] = f"{base['detail']}，{timeaudit['_close_error']}"
    return base


def _sample_age_seconds(
    value: Any,
    now: dt.datetime | None = None,
) -> float | None:
    timestamp: dt.datetime
    if isinstance(value, dt.datetime):
        timestamp = value
    elif isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        try:
            timestamp = dt.datetime.fromisoformat(text)
        except ValueError:
            return None
    else:
        return None

    if timestamp.tzinfo is None:
        timestamp = timestamp.replace(tzinfo=dt.timezone.utc)
    current = now or dt.datetime.now(dt.timezone.utc)
    if current.tzinfo is None:
        current = current.replace(tzinfo=dt.timezone.utc)
    age = (current.astimezone(dt.timezone.utc) - timestamp.astimezone(dt.timezone.utc)).total_seconds()
    return round(max(0.0, age), 1)


def read_memory_snapshot() -> dict[str, Any]:
    if os.name != "nt":
        return _fallback_memory_snapshot()

    class MEMORYSTATUSEX(ctypes.Structure):
        _fields_ = [
            ("dwLength", wintypes.DWORD),
            ("dwMemoryLoad", wintypes.DWORD),
            ("ullTotalPhys", ctypes.c_ulonglong),
            ("ullAvailPhys", ctypes.c_ulonglong),
            ("ullTotalPageFile", ctypes.c_ulonglong),
            ("ullAvailPageFile", ctypes.c_ulonglong),
            ("ullTotalVirtual", ctypes.c_ulonglong),
            ("ullAvailVirtual", ctypes.c_ulonglong),
            ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
        ]

    status = MEMORYSTATUSEX()
    status.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GlobalMemoryStatusEx.argtypes = [ctypes.POINTER(MEMORYSTATUSEX)]
    kernel32.GlobalMemoryStatusEx.restype = wintypes.BOOL
    if not kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
        return _fallback_memory_snapshot()

    total = int(status.ullTotalPhys)
    available = int(status.ullAvailPhys)
    used = max(total - available, 0)
    return {
        "used_percent": round(float(status.dwMemoryLoad), 1),
        "used_gb": _bytes_to_gb(used),
        "available_gb": _bytes_to_gb(available),
        "total_gb": _bytes_to_gb(total),
        "source": "win32",
    }


def _fallback_memory_snapshot() -> dict[str, Any]:
    return {
        "used_percent": None,
        "used_gb": None,
        "available_gb": None,
        "total_gb": None,
        "source": "fallback",
    }


def read_foreground_app() -> dict[str, Any]:
    fallback = {
        "title": None,
        "process_id": None,
        "process_name": None,
        "exe_path": None,
        "source": "fallback",
    }
    if os.name != "nt":
        return fallback

    user32 = ctypes.WinDLL("user32", use_last_error=True)
    user32.GetForegroundWindow.restype = wintypes.HWND
    user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
    user32.GetWindowTextLengthW.restype = ctypes.c_int
    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int
    user32.GetWindowThreadProcessId.argtypes = [
        wintypes.HWND,
        ctypes.POINTER(wintypes.DWORD),
    ]
    user32.GetWindowThreadProcessId.restype = wintypes.DWORD

    hwnd = user32.GetForegroundWindow()
    if not hwnd:
        return fallback

    length = user32.GetWindowTextLengthW(hwnd)
    title_buffer = ctypes.create_unicode_buffer(length + 1)
    user32.GetWindowTextW(hwnd, title_buffer, length + 1)

    pid = wintypes.DWORD(0)
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))

    exe_path = _process_image_path(pid.value) if pid.value else None
    return {
        "title": title_buffer.value or None,
        "process_id": int(pid.value) if pid.value else None,
        "process_name": os.path.basename(exe_path) if exe_path else None,
        "exe_path": exe_path,
        "source": "win32",
    }


def _process_image_path(pid: int) -> str | None:
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.QueryFullProcessImageNameW.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    kernel32.QueryFullProcessImageNameW.restype = wintypes.BOOL
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL

    process_query_limited_information = 0x1000
    handle = kernel32.OpenProcess(process_query_limited_information, False, pid)
    if not handle:
        return None

    try:
        size = wintypes.DWORD(32768)
        path_buffer = ctypes.create_unicode_buffer(size.value)
        ok = kernel32.QueryFullProcessImageNameW(
            handle,
            0,
            path_buffer,
            ctypes.byref(size),
        )
        return path_buffer.value if ok else None
    finally:
        kernel32.CloseHandle(handle)


def enumerate_disks() -> list[dict[str, Any]]:
    if os.name != "nt":
        return [_fallback_disk_info()]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetLogicalDrives.restype = wintypes.DWORD
    kernel32.GetDriveTypeW.argtypes = [wintypes.LPCWSTR]
    kernel32.GetDriveTypeW.restype = wintypes.UINT
    kernel32.GetDiskFreeSpaceExW.argtypes = [
        wintypes.LPCWSTR,
        ctypes.POINTER(ctypes.c_ulonglong),
        ctypes.POINTER(ctypes.c_ulonglong),
        ctypes.POINTER(ctypes.c_ulonglong),
    ]
    kernel32.GetDiskFreeSpaceExW.restype = wintypes.BOOL
    kernel32.GetVolumeInformationW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.LPWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPWSTR,
        wintypes.DWORD,
    ]
    kernel32.GetVolumeInformationW.restype = wintypes.BOOL

    mask = kernel32.GetLogicalDrives()
    disks: list[dict[str, Any]] = []

    for index in range(26):
        if not mask & (1 << index):
            continue
        root = f"{chr(ord('A') + index)}:\\"
        disks.append(_windows_disk_info(kernel32, root))

    return disks or [_fallback_disk_info()]


def _windows_disk_info(kernel32: Any, root: str) -> dict[str, Any]:
    drive_type_code = int(kernel32.GetDriveTypeW(root))
    label = _windows_volume_label(kernel32, root)

    free_to_caller = ctypes.c_ulonglong(0)
    total_bytes = ctypes.c_ulonglong(0)
    total_free_bytes = ctypes.c_ulonglong(0)
    ok = kernel32.GetDiskFreeSpaceExW(
        root,
        ctypes.byref(free_to_caller),
        ctypes.byref(total_bytes),
        ctypes.byref(total_free_bytes),
    )

    total = int(total_bytes.value) if ok else 0
    free = int(total_free_bytes.value) if ok else 0
    used_percent = round(((total - free) / total) * 100, 1) if total else None

    return {
        "drive": root,
        "label": label,
        "used_percent": used_percent,
        "free_gb": _bytes_to_gb(free) if total else None,
        "total_gb": _bytes_to_gb(total) if total else None,
        "drive_type": DRIVE_TYPE_NAMES.get(drive_type_code, "unknown"),
    }


def _windows_volume_label(kernel32: Any, root: str) -> str | None:
    label_buffer = ctypes.create_unicode_buffer(261)
    filesystem_buffer = ctypes.create_unicode_buffer(261)
    serial_number = wintypes.DWORD(0)
    max_component_length = wintypes.DWORD(0)
    filesystem_flags = wintypes.DWORD(0)

    ok = kernel32.GetVolumeInformationW(
        root,
        label_buffer,
        len(label_buffer),
        ctypes.byref(serial_number),
        ctypes.byref(max_component_length),
        ctypes.byref(filesystem_flags),
        filesystem_buffer,
        len(filesystem_buffer),
    )
    return label_buffer.value or None if ok else None


def _fallback_disk_info() -> dict[str, Any]:
    usage = shutil.disk_usage(os.path.abspath(os.sep))
    used = usage.total - usage.free
    return {
        "drive": os.path.abspath(os.sep),
        "label": None,
        "used_percent": round((used / usage.total) * 100, 1) if usage.total else None,
        "free_gb": _bytes_to_gb(usage.free),
        "total_gb": _bytes_to_gb(usage.total),
        "drive_type": "fixed",
    }


def read_physical_disk_topology() -> list[dict[str, Any]]:
    now = time.monotonic()
    with _physical_disk_topology_cache_lock:
        if (
            _physical_disk_topology_cache_value is not None
            and now < _physical_disk_topology_cache_expires_at
        ):
            return [dict(item) for item in _physical_disk_topology_cache_value]

        stale = (
            [dict(item) for item in _physical_disk_topology_cache_value]
            if _physical_disk_topology_cache_value is not None
            else []
        )
        _start_physical_disk_topology_refresh_locked()
        return stale


def _start_physical_disk_topology_refresh_locked() -> None:
    global _physical_disk_topology_refreshing

    if _physical_disk_topology_refreshing:
        return
    _physical_disk_topology_refreshing = True
    thread = threading.Thread(
        target=_refresh_physical_disk_topology_cache,
        daemon=True,
    )
    thread.start()


def _refresh_physical_disk_topology_cache() -> None:
    global _physical_disk_topology_cache_expires_at
    global _physical_disk_topology_cache_value, _physical_disk_topology_refreshing

    try:
        raw = _read_physical_disk_topology_windows()
        if os.name == "nt" and not raw:
            raise OSError("No physical disk sample")
        topology = _filter_physical_disk_topology(raw)
        succeeded = True
    except Exception:
        topology = []
        succeeded = False

    with _physical_disk_topology_cache_lock:
        if succeeded:
            _physical_disk_topology_cache_value = [
                dict(item) for item in topology
            ]
        ttl = (
            PHYSICAL_DISK_TOPOLOGY_TTL_SECONDS
            if succeeded
            else PHYSICAL_DISK_TOPOLOGY_FAILURE_TTL_SECONDS
        )
        _physical_disk_topology_cache_expires_at = time.monotonic() + ttl
        _physical_disk_topology_refreshing = False


def _reset_physical_disk_cache_for_tests() -> None:
    global _physical_disk_topology_cache_expires_at
    global _physical_disk_topology_cache_value, _physical_disk_topology_refreshing

    with _physical_disk_topology_cache_lock:
        _physical_disk_topology_cache_value = None
        _physical_disk_topology_cache_expires_at = 0.0
        _physical_disk_topology_refreshing = False
    sampler = globals().get("_PHYSICAL_DISK_RATE_SAMPLER")
    if sampler is not None and hasattr(sampler, "reset"):
        sampler.reset()


def _physical_disk_rows_wmi() -> list[dict[str, Any]]:
    from win32com.client import GetObject

    storage = GetObject(r"winmgmts:root\Microsoft\Windows\Storage")
    # Read the provider's own enum names (wbemFlagUseAmendedQualifiers).
    disk_class = storage.Get("MSFT_PhysicalDisk", 0x20000)

    def names(field):
        qualifiers = disk_class.Properties_.Item(field).Qualifiers_
        return dict(zip(qualifiers.Item("ValueMap").Value, qualifiers.Item("Values").Value))

    buses, media = names("BusType"), names("MediaType")
    physical = {
        str(p.DeviceId): (buses[str(p.BusType)], media[str(p.MediaType)])
        for p in storage.ExecQuery("SELECT DeviceId,BusType,MediaType FROM MSFT_PhysicalDisk")
    }
    query = GetObject(r"winmgmts:root\cimv2").ExecQuery
    # Join the same two associations by WMI object path, never by disk order or letter.
    partitions = {r.Dependent: r.Antecedent for r in query("SELECT * FROM Win32_DiskDriveToDiskPartition")}
    volumes = {
        v.Path_.Path: dict(drive=v.DeviceID + "\\", label=v.VolumeName or "", drive_type=v.DriveType,
                           capacity_bytes=int(v.Size), free_bytes=int(v.FreeSpace))
        for v in query("SELECT * FROM Win32_LogicalDisk WHERE DriveType=2 OR DriveType=3")
    }
    by_disk = {}
    for link in query("SELECT * FROM Win32_LogicalDiskToPartition"):
        by_disk.setdefault(partitions[link.Antecedent], []).append(volumes.pop(link.Dependent))
    if volumes or not by_disk:
        raise OSError("Incomplete volume associations")
    rows = []
    for disk in query("SELECT * FROM Win32_DiskDrive"):
        index = str(disk.Index)
        bus, kind = physical[index]
        rows.append(dict(device_id=index, model=disk.Model or "", bus_type=bus, media_type=kind,
                         interface_type=disk.InterfaceType or "", capacity_bytes=int(disk.Size or 0),
                         pnp_device_id=disk.PNPDeviceID or "", volumes=by_disk.pop(disk.Path_.Path, [])))
    if not rows or by_disk:
        raise OSError("Incomplete disk associations")
    return rows


def _read_physical_disk_topology_windows() -> list[dict[str, Any]]:
    if os.name != "nt":
        return []
    # A blocked provider must not strand the refresh worker. Share the original
    # deadline with PowerShell if pywin32 is absent or the WMI joins are incomplete.
    deadline = time.monotonic() + 10.0
    if find_spec("win32com") is not None:
        result = subprocess.run(
            [sys.executable, "-B", "-X", "utf8", "-c",
             "import json, metrics_agent as m; print(json.dumps(m._physical_disk_rows_wmi()))"],
            cwd=os.path.dirname(__file__), capture_output=True, timeout=10.0,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        if result.returncode == 0:
            return json.loads(result.stdout)

    powershell = shutil.which("powershell.exe") or shutil.which("pwsh.exe")
    if powershell is None:
        raise OSError("PowerShell is unavailable")

    script = r"""
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$physicalById = @{}
try {
    Get-PhysicalDisk -ErrorAction Stop | ForEach-Object {
        $physicalById["$($_.DeviceId)"] = $_
    }
} catch {}
$result = @(
    Get-CimInstance Win32_DiskDrive -ErrorAction Stop | ForEach-Object {
        $disk = $_
        $volumes = @()
        Get-CimAssociatedInstance -InputObject $disk -Association Win32_DiskDriveToDiskPartition -ErrorAction SilentlyContinue |
            ForEach-Object {
                Get-CimAssociatedInstance -InputObject $_ -Association Win32_LogicalDiskToPartition -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        $volumes += [pscustomobject]@{
                            drive = "$($_.DeviceID)\"
                            label = "$($_.VolumeName)"
                            capacity_bytes = [uint64]$_.Size
                            free_bytes = [uint64]$_.FreeSpace
                            drive_type = [int]$_.DriveType
                        }
                    }
            }
        $physical = $physicalById["$($disk.Index)"]
        [pscustomobject]@{
            device_id = "$($disk.Index)"
            model = "$($disk.Model)"
            bus_type = if ($null -ne $physical) { "$($physical.BusType)" } else { "$($disk.InterfaceType)" }
            interface_type = "$($disk.InterfaceType)"
            media_type = if ($null -ne $physical) { "$($physical.MediaType)" } else { "$($disk.MediaType)" }
            capacity_bytes = [uint64]$disk.Size
            pnp_device_id = "$($disk.PNPDeviceID)"
            volumes = @($volumes)
        }
    }
)
ConvertTo-Json -InputObject @($result) -Depth 6 -Compress
"""
    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    result = subprocess.run(
        [powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=max(0.01, deadline - time.monotonic()),
        creationflags=creationflags,
        check=False,
    )
    if result.returncode != 0:
        raise OSError(_empty_to_none(result.stderr) or "physical disk query failed")
    text = result.stdout.lstrip("\ufeff").strip()
    if not text:
        return []
    payload = json.loads(text)
    if isinstance(payload, dict):
        payload = [payload]
    if not isinstance(payload, list):
        raise ValueError("physical disk query did not return a list")
    return [item for item in payload if isinstance(item, dict)]


def _filter_physical_disk_topology(
    raw_disks: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    filtered: list[dict[str, Any]] = []
    for raw in raw_disks:
        if not isinstance(raw, dict):
            continue
        capacity_bytes = _parse_counter_int(raw.get("capacity_bytes")) or 0
        raw_volumes = raw.get("volumes")
        volumes = raw_volumes if isinstance(raw_volumes, list) else []
        if _physical_disk_is_excluded(raw, volumes, capacity_bytes):
            continue

        normalized_volumes: list[dict[str, Any]] = []
        for volume in volumes:
            if not isinstance(volume, dict):
                continue
            drive = _normalize_volume_drive(volume.get("drive"))
            volume_capacity = _parse_counter_int(volume.get("capacity_bytes"))
            free_bytes = _parse_counter_int(volume.get("free_bytes"))
            normalized_volumes.append(
                {
                    "drive": drive,
                    "label": _empty_to_none(volume.get("label")),
                    "capacity_bytes": volume_capacity,
                    "free_bytes": free_bytes,
                }
            )

        measured_capacity = sum(
            int(volume["capacity_bytes"])
            for volume in normalized_volumes
            if volume["capacity_bytes"] is not None
        )
        measured_free = sum(
            int(volume["free_bytes"])
            for volume in normalized_volumes
            if volume["free_bytes"] is not None
        )
        used_percent = (
            round(((measured_capacity - measured_free) / measured_capacity) * 100, 1)
            if measured_capacity > 0 and measured_free <= measured_capacity
            else None
        )
        volume_drives = sorted(
            {
                str(volume["drive"])
                for volume in normalized_volumes
                if volume["drive"] is not None
            }
        )
        filtered.append(
            {
                "device_id": _empty_to_none(raw.get("device_id")) or str(len(filtered)),
                "model": _empty_to_none(raw.get("model")),
                "bus_type": _empty_to_none(raw.get("bus_type")),
                "media_type": _empty_to_none(raw.get("media_type")),
                "volume_drives": volume_drives,
                "capacity_gb": _bytes_to_gb(capacity_bytes) if capacity_bytes > 0 else None,
                "used_percent": used_percent,
                "free_gb": _bytes_to_gb(measured_free) if measured_capacity > 0 else None,
            }
        )
    return sorted(filtered, key=lambda item: _device_id_sort_key(item.get("device_id")))


def _physical_disk_is_excluded(
    raw: dict[str, Any],
    volumes: list[Any],
    capacity_bytes: int,
) -> bool:
    labels = [
        (_empty_to_none(volume.get("label")) or "").casefold()
        for volume in volumes
        if isinstance(volume, dict)
    ]
    if "recover" in labels:
        return True

    identity = " ".join(
        _empty_to_none(raw.get(key)) or ""
        for key in (
            "model",
            "bus_type",
            "interface_type",
            "media_type",
            "pnp_device_id",
        )
    ).casefold()
    virtual_markers = (
        "ramdisk",
        "ram disk",
        "romex",
        "virtual disk",
        "file backed virtual",
    )
    if any(marker in identity for marker in virtual_markers) or "devdrive" in labels:
        return True

    removable = (
        "usb" in identity
        or any(
            _parse_counter_int(volume.get("drive_type")) == 2
            or (_empty_to_none(volume.get("drive_type")) or "").casefold() == "removable"
            for volume in volumes
            if isinstance(volume, dict)
        )
    )
    return removable and 0 < capacity_bytes < SMALL_REMOVABLE_DISK_BYTES


def _normalize_volume_drive(value: Any) -> str | None:
    text = _empty_to_none(value)
    if text is None:
        return None
    if re.fullmatch(r"[A-Za-z]:", text):
        text += "\\"
    return text[0].upper() + text[1:] if re.match(r"^[A-Za-z]:", text) else text


def _device_id_sort_key(value: Any) -> tuple[int, str]:
    text = _empty_to_none(value) or ""
    parsed = _parse_counter_int(text)
    return (parsed if parsed is not None else 2**31 - 1, text)


def _physical_disk_key(disk):
    drives = tuple(d.rstrip("\\").upper() for d in disk.get("volume_drives") or ())
    return (disk.get("device_id"), disk.get("model"), disk.get("capacity_gb"), drives)


class PhysicalDiskRateSampler:
    def __init__(
        self,
        read_counters: Callable[[], Any | None] | None = None,
        now: Callable[[], float] | None = None,
    ):
        self._read_counters = read_counters or _read_disk_io_counters_psutil
        self._now = now or time.monotonic
        self._last: dict[tuple, tuple[float, int, int, int]] = {}

    def reset(self) -> None:
        self._last = {}

    def sample(
        self,
        topology: list[dict[str, Any]],
    ) -> dict[str, dict[str, Any]]:
        try:
            counters = self._read_counters()
        except Exception:
            counters = None
        timestamp = self._now()
        counter_map = counters if isinstance(counters, dict) else {}
        results: dict[str, dict[str, Any]] = {}
        next_last: dict[tuple, tuple[float, int, int, int]] = {}

        for disk in topology:
            device_id = _empty_to_none(disk.get("device_id"))
            if device_id is None:
                continue
            counter = _physical_disk_counter(counter_map, device_id)
            if counter is None:
                results[device_id] = {
                    "read_bytes_per_second": None,
                    "write_bytes_per_second": None,
                    "activity_percent": None,
                    "source": "fallback",
                    "status": "unavailable",
                }
                continue

            read_bytes = _parse_counter_int(getattr(counter, "read_bytes", None))
            write_bytes = _parse_counter_int(getattr(counter, "write_bytes", None))
            busy_time = _physical_disk_busy_time_ms(counter)
            if read_bytes is None or write_bytes is None or busy_time is None:
                results[device_id] = {
                    "read_bytes_per_second": None,
                    "write_bytes_per_second": None,
                    "activity_percent": None,
                    "source": "fallback",
                    "status": "unavailable",
                }
                continue

            current = (timestamp, read_bytes, write_bytes, busy_time)
            key = _physical_disk_key(disk)
            next_last[key] = current
            previous = self._last.get(key)
            read_rate = None
            write_rate = None
            activity = None
            status = "warming"
            if previous is not None:
                elapsed = timestamp - previous[0]
                read_delta = read_bytes - previous[1]
                write_delta = write_bytes - previous[2]
                busy_delta = busy_time - previous[3]
                if 0 < elapsed <= SNAPSHOT_MAX_AGE_SECONDS and min(read_delta, write_delta, busy_delta) >= 0:
                    read_rate = round(read_delta / elapsed, 1)
                    write_rate = round(write_delta / elapsed, 1)
                    activity = round(
                        min(100.0, max(0.0, busy_delta / (elapsed * 10.0))),
                        1,
                    )
                    status = (
                        "active"
                        if read_rate > 0 or write_rate > 0 or activity > 0
                        else "idle"
                    )
            results[device_id] = {
                "read_bytes_per_second": read_rate,
                "write_bytes_per_second": write_rate,
                "activity_percent": activity,
                "source": "psutil",
                "status": status,
            }

        self._last = next_last
        return results


def _read_disk_io_counters_psutil() -> dict[str, Any] | None:
    psutil = _optional_import("psutil")
    if psutil is None:
        return None
    try:
        # Keep counter resets visible to the rate sampler, including after a disk swap.
        return psutil.disk_io_counters(perdisk=True, nowrap=False)
    except Exception:
        return None


def _physical_disk_counter(counters: dict[str, Any], device_id: str) -> Any | None:
    expected = f"physicaldrive{device_id}".casefold()
    for name, counter in counters.items():
        normalized = str(name).replace("\\", "").casefold()
        if normalized == expected:
            return counter
    return None


def _physical_disk_busy_time_ms(counter: Any) -> int | None:
    busy_time = _parse_counter_int(getattr(counter, "busy_time", None))
    if busy_time is not None:
        return busy_time
    read_time = _parse_counter_int(getattr(counter, "read_time", None))
    write_time = _parse_counter_int(getattr(counter, "write_time", None))
    if read_time is None or write_time is None:
        return None
    return read_time + write_time


_PHYSICAL_DISK_RATE_SAMPLER = PhysicalDiskRateSampler()


def _merge_disk_sensors(disks, lhm):
    sensors = lhm.get("disk_sensors")
    if not isinstance(sensors, list) or not sensors:
        return
    matches = _match_lhm_disk_sensors(disks, sensors)
    stale = lhm.get("status") == "stale"
    old = stale and time.monotonic() - lhm.get("sampled_at_monotonic", 0) >= LHM_STALE_ALERT_SECONDS
    for disk in disks:
        sensor = matches.get(disk["device_id"])
        if not sensor:
            continue
        disk["source"] = _append_source(disk["source"], "lhm_stale" if stale else "lhm")
        disk["temperature_celsius"] = sensor.get("temperature_celsius")
        if sensor.get("activity_percent") is not None:
            disk["activity_percent"] = sensor["activity_percent"]
            disk["status"] = "active" if float(sensor["activity_percent"]) > 0.1 else "idle"
        disk["stale_fields"] = [k for k in ("activity_percent", "temperature_celsius")
                                if old and sensor.get(k) is not None]


def read_physical_disks(*, include_sensors=True) -> list[dict[str, Any]]:
    topology = read_physical_disk_topology()
    if not topology:
        _PHYSICAL_DISK_RATE_SAMPLER.reset()
        return []
    rates = _PHYSICAL_DISK_RATE_SAMPLER.sample(topology)
    result: list[dict[str, Any]] = []
    for disk in topology:
        device_id = str(disk.get("device_id"))
        rate = rates.get(device_id, {})
        status = _empty_to_none(rate.get("status")) or "unavailable"
        source = "win32_cim"
        if rate.get("source") == "psutil":
            source = _append_source(source, "psutil")
        result.append(
            {
                "device_id": device_id,
                "model": disk.get("model"),
                "bus_type": disk.get("bus_type"),
                "media_type": disk.get("media_type"),
                "volume_drives": list(disk.get("volume_drives") or []),
                "capacity_gb": disk.get("capacity_gb"),
                "used_percent": disk.get("used_percent"),
                "free_gb": disk.get("free_gb"),
                "read_bytes_per_second": rate.get("read_bytes_per_second"),
                "write_bytes_per_second": rate.get("write_bytes_per_second"),
                "activity_percent": rate.get("activity_percent"),
                "temperature_celsius": None,
                "stale_fields": [],
                "source": source,
                "status": status,
            }
        )
    if include_sensors:
        _merge_disk_sensors(result, read_lhm_sensor_snapshot())
        result.sort(key=_physical_disk_display_sort_key)
    return result


def _physical_disk_display_sort_key(disk: dict[str, Any]) -> tuple[int, tuple[int, str]]:
    drives = {
        str(drive).upper().rstrip("\\") + ":"
        if re.fullmatch(r"[A-Za-z]", str(drive).strip())
        else str(drive).upper().rstrip("\\")
        for drive in disk.get("volume_drives") or []
    }
    bus_type = (_empty_to_none(disk.get("bus_type")) or "").casefold()
    media_type = (_empty_to_none(disk.get("media_type")) or "").casefold()
    if "C:" in drives:
        priority = 0
    elif "usb" in bus_type or "removable" in media_type:
        priority = 3
    elif "nvme" in bus_type:
        priority = 1
    elif "hdd" in media_type or "sata" in bus_type:
        priority = 2
    else:
        priority = 4
    return (priority, _device_id_sort_key(disk.get("device_id")))


def _match_lhm_disk_sensors(
    topology: list[dict[str, Any]],
    sensors: list[dict[str, Any]],
) -> dict[str, dict[str, Any]]:
    matches: dict[str, dict[str, Any]] = {}
    used: set[int] = set()

    for disk in topology:
        device_id = str(disk.get("device_id"))
        model = _normalize_disk_model(disk.get("model"))
        for index, sensor in enumerate(sensors):
            if index in used or not isinstance(sensor, dict):
                continue
            sensor_model = _normalize_disk_model(sensor.get("model"))
            if model and sensor_model and (
                model == sensor_model
                or (len(model) >= 6 and model in sensor_model)
                or (len(sensor_model) >= 6 and sensor_model in model)
            ):
                matches[device_id] = sensor
                used.add(index)
                break

    for disk in topology:
        device_id = str(disk.get("device_id"))
        if device_id in matches:
            continue
        capacity = _parse_float(disk.get("capacity_gb"))
        if capacity is None or capacity <= 0:
            continue
        candidates: list[tuple[float, int, dict[str, Any]]] = []
        for index, sensor in enumerate(sensors):
            if index in used or not isinstance(sensor, dict):
                continue
            sensor_capacity = _parse_float(sensor.get("total_space_gb"))
            if sensor_capacity is None or sensor_capacity <= 0:
                continue
            difference = abs(sensor_capacity - capacity) / max(sensor_capacity, capacity)
            if difference <= 0.12:
                candidates.append((difference, index, sensor))
        if len(candidates) == 1:
            _, index, sensor = candidates[0]
            matches[device_id] = sensor
            used.add(index)
    return matches


def _normalize_disk_model(value: Any) -> str:
    text = (_empty_to_none(value) or "").casefold()
    return re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "", text)


class NetworkRateSampler:
    def __init__(
        self,
        read_counters: Callable[[], Any | None] | None = None,
        now: Callable[[], float] | None = None,
        latency_sampler: Any | None = None,
    ):
        self._read_counters = read_counters or _read_network_counters_psutil
        self._now = now or time.monotonic
        self._latency_sampler = latency_sampler or NetworkLatencySampler()
        self._last: tuple[float, int, int, str] | None = None

    def sample(self) -> dict[str, Any]:
        return _with_panel_latency(self.sample_rates(), self.sample_latency())

    def sample_rates(self) -> dict[str, Any]:
        current = self._safe_read_counters()
        timestamp = self._now()
        rx_rate = None
        tx_rate = None

        if current is not None:
            rx_total = _parse_counter_int(_network_counter_field(current, "bytes_recv"))
            tx_total = _parse_counter_int(_network_counter_field(current, "bytes_sent"))
            interface_name = _empty_to_none(
                _network_counter_field(current, "interface_name")
            ) or "legacy"
            if rx_total is not None and tx_total is not None:
                if self._last is not None:
                    previous_time, previous_rx, previous_tx, previous_interface = self._last
                    elapsed = timestamp - previous_time
                    rx_delta = rx_total - previous_rx
                    tx_delta = tx_total - previous_tx
                    if (
                        interface_name == previous_interface
                        and 0 < elapsed <= SNAPSHOT_MAX_AGE_SECONDS
                        and rx_delta >= 0
                        and tx_delta >= 0
                    ):
                        rx_rate = round(rx_delta / elapsed, 1)
                        tx_rate = round(tx_delta / elapsed, 1)
                self._last = (timestamp, rx_total, tx_total, interface_name)
            else:
                self._last = None
        else:
            interface_name = None
            # A missing/ambiguous public interface is an evidence gap, not a
            # zero-traffic sample. Discard the old baseline so a later recovery
            # cannot report an average that spans the unobserved interval.
            self._last = None

        source = "fallback"
        if current is not None:
            source = _empty_to_none(_network_counter_field(current, "source")) or "psutil"

        return {
            "rx_bytes_per_sec": rx_rate,
            "tx_bytes_per_sec": tx_rate,
            "download_bytes_per_second": rx_rate,
            "upload_bytes_per_second": tx_rate,
            "addresses": _local_addresses(),
            "interface_name": interface_name,
            "source": source,
        }

    def _safe_read_counters(self) -> Any | None:
        try:
            return self._read_counters()
        except Exception:
            return None

    def sample_latency(self) -> dict[str, Any]:
        """Share the existing probe without collecting addresses or rate counters."""
        return self._latency_sampler.sample()


def _read_network_counters_psutil() -> Any | None:
    psutil = _optional_import("psutil")
    if psutil is None:
        return None
    try:
        counters = psutil.net_io_counters(pernic=True, nowrap=False)
    except Exception:
        return None
    if not isinstance(counters, dict):
        return None
    interface_name = (
        _configured_public_network_interface()
        or _cached_public_network_interface()
    )
    if interface_name is None or interface_name not in counters:
        return None
    counter = counters[interface_name]
    rx_total = _parse_counter_int(getattr(counter, "bytes_recv", None))
    tx_total = _parse_counter_int(getattr(counter, "bytes_sent", None))
    if rx_total is None or tx_total is None:
        return None
    return {
        "bytes_recv": rx_total,
        "bytes_sent": tx_total,
        "interface_name": interface_name,
        "source": "psutil_public_egress",
    }


def _network_counter_field(counter: Any, name: str) -> Any:
    if isinstance(counter, dict):
        return counter.get(name)
    return getattr(counter, name, None)


def _configured_public_network_interface() -> str | None:
    config = _load_config()
    network = config.get("network")
    if not isinstance(network, dict):
        return None
    return _empty_to_none(network.get("publicInterface"))


def _select_public_egress_interface(candidates: list[dict[str, Any]]) -> str | None:
    eligible: list[tuple[float, str]] = []
    for candidate in candidates:
        if not isinstance(candidate, dict):
            continue
        alias = _empty_to_none(candidate.get("interface_alias"))
        gateway = _empty_to_none(candidate.get("ipv4_gateway"))
        if (
            alias is None
            or gateway is None
            or candidate.get("hardware_interface") is not True
            or candidate.get("virtual") is True
            or str(candidate.get("status") or "").casefold() != "up"
        ):
            continue
        route_metric = _parse_float(candidate.get("route_metric"))
        interface_metric = _parse_float(candidate.get("interface_metric"))
        if route_metric is None or interface_metric is None:
            continue
        eligible.append((route_metric + interface_metric, alias))
    return _best_egress(eligible)


def _best_egress(eligible: list[tuple[float, str]], preferred: str | None = None) -> str | None:
    best_metric = min((metric for metric, _ in eligible), default=None)
    best = [alias for metric, alias in eligible if metric == best_metric]
    return best[0] if len(best) == 1 else preferred if preferred in best else None


def _cached_public_network_interface() -> str | None:
    global _network_interface_refreshing

    now = time.monotonic()
    with _network_interface_cache_lock:
        if (
            _network_interface_cache_value is not None
            and now < _network_interface_cache_expires_at
        ):
            return _network_interface_cache_value
        if not _network_interface_refreshing:
            _network_interface_refreshing = True
            threading.Thread(
                target=_refresh_public_network_interface,
                daemon=True,
            ).start()
        return _network_interface_cache_value


def _refresh_public_network_interface() -> None:
    global _network_interface_cache_value, _network_interface_cache_expires_at
    global _network_interface_refreshing

    try:
        selected = _select_public_egress_interface(
            _read_public_egress_candidates_windows()
        )
    except Exception:
        selected = None
    ttl = (
        NETWORK_INTERFACE_CACHE_TTL_SECONDS
        if selected is not None
        else NETWORK_INTERFACE_FAILURE_TTL_SECONDS
    )
    with _network_interface_cache_lock:
        _network_interface_cache_value = selected
        _network_interface_cache_expires_at = time.monotonic() + ttl
        _network_interface_refreshing = False


def _read_public_egress_candidates_windows() -> list[dict[str, Any]]:
    if os.name != "nt":
        return []
    powershell = shutil.which("powershell.exe") or shutil.which("pwsh.exe")
    if powershell is None:
        return []
    script = r"""
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$result = @(
    Get-NetIPConfiguration -All -ErrorAction Stop | ForEach-Object {
        $configuration = $_
        $adapter = $configuration.NetAdapter
        $gateway = @($configuration.IPv4DefaultGateway | Select-Object -First 1)
        if ($null -eq $adapter -or $gateway.Count -ne 1) { return }
        $routes = @(
            Get-NetRoute -InterfaceIndex $configuration.InterfaceIndex -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Sort-Object RouteMetric
        )
        $ipInterface = Get-NetIPInterface -InterfaceIndex $configuration.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($routes.Count -lt 1 -or $null -eq $ipInterface) { return }
        [pscustomobject]@{
            interface_alias = [string]$configuration.InterfaceAlias
            interface_index = [int]$configuration.InterfaceIndex
            hardware_interface = [bool]$adapter.HardwareInterface
            virtual = [bool]$adapter.Virtual
            status = [string]$adapter.Status
            ipv4_gateway = [string]$gateway[0].NextHop
            route_metric = [int]$routes[0].RouteMetric
            interface_metric = [int]$ipInterface.InterfaceMetric
        }
    }
)
ConvertTo-Json -InputObject @($result) -Depth 4 -Compress
"""
    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        result = subprocess.run(
            [powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15.0,
            creationflags=creationflags,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    if result.returncode != 0:
        return []
    text = result.stdout.lstrip("\ufeff").strip()
    if not text:
        return []
    payload = json.loads(text)
    if isinstance(payload, dict):
        payload = [payload]
    return [item for item in payload if isinstance(item, dict)] if isinstance(payload, list) else []


def _parse_counter_int(value: Any) -> int | None:
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _with_panel_latency(rates: dict[str, Any], latency: dict[str, Any]) -> dict[str, Any]:
    # The panel has no separate stale label for jitter after a lost reply.
    valid = latency.get("ping_ms") is not None and latency.get("jitter_sample_count", 0) >= 2
    source = rates.get("source")
    return {
        **rates, "source": _append_source(source, "ping") if latency.get("source") == "ping" else source,
        "ping_ms": latency.get("ping_ms"), "jitter_ms": latency.get("jitter_ms") if valid else None,
        "packet_loss_percent": latency.get("packet_loss_percent"), "latency_status": latency.get("status", "unavailable"),
    }


class _IfRow2(ctypes.Structure):
    # MIB_IF_ROW2 (netioapi.h). Keep the unused fields for native alignment.
    _fields_ = [
        ("luid", ctypes.c_uint64), ("index", wintypes.DWORD), ("guid", ctypes.c_ubyte * 16),
        ("alias", ctypes.c_wchar * 257), ("description", ctypes.c_wchar * 257),
        ("address_length", wintypes.DWORD), ("addresses", ctypes.c_ubyte * 64),
        ("mtu", wintypes.DWORD), ("kind", wintypes.DWORD), ("tunnel", wintypes.DWORD),
        ("media_and_access", wintypes.DWORD * 4), ("flags", ctypes.c_ubyte),
        ("status", wintypes.DWORD), ("admin", wintypes.DWORD), ("media_state", wintypes.DWORD),
        ("network", ctypes.c_ubyte * 16), ("connection", wintypes.DWORD), ("statistics", ctypes.c_uint64 * 20),
    ]


class _ForwardRow2(ctypes.Structure):
    # MIB_IPFORWARD_ROW2 with an IP_ADDRESS_PREFIX and a SOCKADDR_INET next hop.
    _fields_ = [("luid", ctypes.c_uint64), ("index", wintypes.DWORD), ("prefix", wintypes.DWORD * 8),
                ("next_hop", wintypes.DWORD * 7), ("attributes", wintypes.DWORD * 8)]


@dataclass(frozen=True)
class _ProbePath:
    interface: tuple[int, int, bytes, bytes, int]
    source: int
    target: int


def _network_probe_path() -> _ProbePath | None:
    """Read only the IPv4 default routes and the active physical NICs behind them."""
    target = _network_ping_target()
    if os.name != "nt":
        return None
    try:
        packed = socket.inet_pton(socket.AF_INET, target)
    except OSError:
        packed = socket.inet_aton(socket.gethostbyname(target))
    address = int.from_bytes(packed, "little")
    api = ctypes.WinDLL("iphlpapi")
    size = wintypes.DWORD(16384)
    table = ctypes.create_string_buffer(size.value)
    status = api.GetIpForwardTable(table, ctypes.byref(size), False)
    if status == 122:  # ERROR_INSUFFICIENT_BUFFER
        table = ctypes.create_string_buffer(size.value)
        status = api.GetIpForwardTable(table, ctypes.byref(size), False)
    if status:
        return None
    paths, costs = {}, []
    # MIB_IPFORWARDROW has 14 DWORDs. On Vista+ Metric1 already includes the interface cost.
    for offset in range(4, 4 + 56 * struct.unpack_from("<I", table)[0], 56):
        dest, mask, _, hop, index, kind, _, _, _, metric = struct.unpack_from("<10I", table, offset)
        if dest or mask or not hop or kind != 4 or metric == 0xFFFFFFFF:
            continue
        nic = _IfRow2(index=index)
        # MibIfEntryNormalWithoutStatistics avoids polling packet counters or drivers.
        if api.GetIfEntry2Ex(2, ctypes.byref(nic)) or nic.status != 1 or nic.media_state == 2:
            continue
        if nic.kind not in (6, 71) or nic.tunnel or nic.flags & 3 != 1:  # Ethernet/WLAN, hardware, no filter
            continue
        # Ask Windows to choose a valid source on this interface, including multi-address NICs.
        destination = (wintypes.DWORD * 7)(socket.AF_INET, address)  # SOCKADDR_INET
        source, route = (wintypes.DWORD * 7)(), _ForwardRow2()
        if api.GetBestRoute2(None, index, None, destination, 0, ctypes.byref(route), source):
            continue
        if route.luid != nic.luid or route.index != index or route.next_hop[1] != hop or source[0] & 0xFFFF != socket.AF_INET:
            continue
        ip = ipaddress.IPv4Address(bytes(source)[4:8])
        if ip.is_unspecified or ip.is_loopback or ip.is_link_local or ip.is_multicast:
            continue
        identity = (index, nic.luid, bytes(nic.guid), bytes(nic.network), hop)
        paths[nic.alias] = _ProbePath(identity, source[1], address)
        costs.append((metric, nic.alias))
    chosen = paths.get(_best_egress(costs, _configured_public_network_interface()))
    # IcmpSendEcho2Ex binds by address, so the source must identify one physical NIC.
    return chosen if chosen and sum(p.source == chosen.source for p in paths.values()) == 1 else None


class NetworkLatencySampler:
    def __init__(
        self,
        read_ping_ms: Callable[[], float | None] | None = None,
        now: Callable[[], float] | None = None,
        ttl_seconds: float = NETWORK_LATENCY_TTL_SECONDS,
        wall_time: Callable[[], float] | None = None,
    ):
        self._read_ping_ms = read_ping_ms
        self._now = now or time.monotonic
        self._ttl_seconds = ttl_seconds
        self._wall_time = wall_time or time.time
        self._lock = threading.Lock()
        self._refreshing = False
        self._refresh_thread: threading.Thread | None = None
        self._reset_path(None)

    def _reset_path(self, path: _ProbePath | None) -> None:
        self._path = path
        self._last_result: dict[str, Any] | None = None
        self._last_expires_at = 0.0
        self._stale_at = 0.0
        self._history: deque[float] = deque(maxlen=15)
        self._outcome_history: deque[bool] = deque(maxlen=15)
        self._attempt_times: deque[tuple[float, float]] = deque(maxlen=15)
        self._success_times: deque[tuple[float, float]] = deque(maxlen=15)

    def _check_path(self) -> None:
        try:
            current = _network_probe_path()
        except (OSError, ValueError, AttributeError):
            current = None
        if current != self._path:
            self._reset_path(current)

    def sample(self) -> dict[str, Any]:
        with self._lock:
            if self._read_ping_ms is None:
                self._check_path()
            now = self._now()
            if self._last_result is not None and now < self._last_expires_at:
                return dict(self._last_result)

            ready = self._read_ping_ms is not None or self._path is not None
            if ready and not self._refreshing:
                # Retry attempts must not keep an old observation fresh indefinitely.
                self._stale_at = min(self._stale_at, now + NETWORK_PING_TIMEOUT_MS / 1000)
                self._start_refresh_locked()

            if self._last_result is None:
                return {
                    "ping_ms": None,
                    "jitter_ms": None,
                    "packet_loss_percent": None,
                    "source": "ping" if ready else "fallback",
                    "status": "connecting" if ready else "unavailable",
                    **self._observation_metadata(),
                }
            result = dict(self._last_result)
            if now >= self._stale_at:
                result["status"] = "stale"
            return result

    def _start_refresh_locked(self) -> None:
        self._refreshing = True
        self._refresh_thread = threading.Thread(target=self._refresh, args=(self._path,), daemon=True)
        self._refresh_thread.start()

    def _refresh(self, path: _ProbePath | None = None) -> None:
        try:
            ping_ms = _round_float_or_none(self._read_ping_ms() if self._read_ping_ms else _read_ping_ms(path))
        except Exception:
            with self._lock:
                self._refreshing = False
            return  # Failure to run the probe is not a missing reply.
        completed_at = self._now()
        observed_at = self._wall_time()
        with self._lock:
            if path is not None:
                self._check_path()
                if path is not self._path:  # Also discard a late reply after A -> B -> A.
                    self._refreshing = False
                    return
            succeeded = ping_ms is not None
            self._outcome_history.append(succeeded)
            self._attempt_times.append((observed_at, completed_at))
            if ping_ms is not None:
                # Retain stale jitter at its original time until a reply arrives.
                # Never bridge a gap beyond the telemetry freshness window.
                if self._success_times and completed_at - self._success_times[-1][1] > NETWORK_JITTER_MAX_GAP_SECONDS:
                    self._history.clear()
                    self._success_times.clear()
                self._history.append(ping_ms)
                self._success_times.append((observed_at, completed_at))
            failures = self._outcome_history.count(False)
            packet_loss = round(failures / len(self._outcome_history) * 100.0, 1)
            self._last_result = {
                "ping_ms": ping_ms,
                "jitter_ms": _network_jitter(self._history) if self._history else None,
                "packet_loss_percent": packet_loss,
                "source": "ping",
                "status": "live" if succeeded else "unavailable",
                **self._observation_metadata(),
            }
            self._last_expires_at = completed_at + self._ttl_seconds
            # A regular refresh can start one sampler tick after the cache expires.
            self._stale_at = self._last_expires_at + SNAPSHOT_INTERVAL_SECONDS + NETWORK_PING_TIMEOUT_MS / 1000
            self._refreshing = False

    def _observation_metadata(self) -> dict[str, Any]:
        def window(times):
            return (times[0][0], times[-1][0], round(max(0.0, times[-1][1] - times[0][1]), 3)) if times else (None, None, None)
        start, end, seconds = window(self._attempt_times)
        jitter_start, jitter_end, jitter_seconds = window(self._success_times)
        return {"observed_at_unix": end, "attempt_count": len(self._outcome_history),
                "success_count": sum(self._outcome_history), "window_start_unix": start,
                "window_end_unix": end, "window_seconds": seconds,
                "jitter_observed_at_unix": jitter_end, "jitter_sample_count": len(self._history),
                "jitter_window_start_unix": jitter_start, "jitter_window_end_unix": jitter_end,
                "jitter_window_seconds": jitter_seconds}


def _network_jitter(history: deque[float]) -> float:
    values = list(history)
    if len(values) < 2:
        return 0.0
    diffs = [abs(values[index] - values[index - 1]) for index in range(1, len(values))]
    return round(sum(diffs) / len(diffs), 1)


def _read_ping_ms(path: _ProbePath | None = None) -> float | None:
    path = path or _network_probe_path()
    if path is None or not path.source:
        raise OSError("No unambiguous physical IPv4 source")
    api = ctypes.WinDLL("iphlpapi", use_last_error=True)
    api.IcmpCreateFile.restype = wintypes.HANDLE
    api.IcmpCloseHandle.argtypes = (wintypes.HANDLE,)
    api.IcmpSendEcho2Ex.restype = wintypes.DWORD
    api.IcmpSendEcho2Ex.argtypes = (
        wintypes.HANDLE, wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
        ctypes.c_void_p, wintypes.WORD, ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD)
    handle = api.IcmpCreateFile()
    if not handle or handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    payload, reply = ctypes.create_string_buffer(32), (wintypes.DWORD * 128)()
    try:
        count = api.IcmpSendEcho2Ex(handle, None, None, None, path.source, path.target, payload, 32,
                                    None, reply, ctypes.sizeof(reply), NETWORK_PING_TIMEOUT_MS)
        if not count and (status := ctypes.get_last_error()) not in {11002, 11003, 11010}:
            raise ctypes.WinError(status)
        # ICMP_ECHO_REPLY starts with address, status and round trip time (ms).
        return float(reply[2]) if count and not reply[1] else None
    finally:
        api.IcmpCloseHandle(handle)


def _network_ping_target() -> str:
    network = _load_config().get("network")
    target = _empty_to_none(network.get("pingHost")) if isinstance(network, dict) else None
    return target or NETWORK_PING_TARGET


_NETWORK_SAMPLER = NetworkRateSampler()


def read_network_snapshot() -> dict[str, Any]:
    return _NETWORK_SAMPLER.sample()


def public_telemetry_projection(latency: dict[str, Any], dpc: dict[str, Any]) -> dict[str, Any]:
    """Explicit projection: never return targets, addresses, config or raw errors."""
    network = {key: latency.get(key) for key in (
        "jitter_ms", "packet_loss_percent", "observed_at_unix", "status",
        "attempt_count", "success_count", "window_start_unix", "window_end_unix", "window_seconds",
        "jitter_observed_at_unix", "jitter_sample_count", "jitter_window_start_unix",
        "jitter_window_end_unix", "jitter_window_seconds")}
    network["latency_ms"] = latency.get("ping_ms")
    network["status"] = network["status"] or "unavailable"
    if (network["jitter_sample_count"] or 0) < 2:
        network["jitter_ms"] = None
        network["jitter_status"] = "unavailable"
    else:
        network["jitter_status"] = "live" if network["status"] == "live" else "stale"
    system = {key: dpc.get(key) for key in ("dpc_usage_percent", "observed_at_unix", "status")}
    system["status"] = system["status"] or "unavailable"
    return {"schema": "turzx.public-telemetry.v1", "network": network, "system": system}


def read_public_telemetry() -> dict[str, Any]:
    # Each source is independent. No full snapshot/private collector runs here.
    try:
        latency = _NETWORK_SAMPLER.sample_latency()
    except Exception:
        latency = {}
    try:
        dpc = _DPC_TIME_SAMPLER.sample_observation()
    except Exception:
        dpc = {}
    return public_telemetry_projection(latency, dpc)


def _local_addresses() -> list[str]:
    addresses: set[str] = {"127.0.0.1"}

    # Avoid hostname/FQDN DNS lookups here; they can block the network collector
    # for several seconds on some Windows networks.
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.settimeout(0.05)
            probe.connect(("8.8.8.8", 80))
            addresses.add(str(probe.getsockname()[0]))
    except OSError:
        pass

    return sorted(addresses)


class ProcessActivitySampler:
    def __init__(
        self,
        process_iter: Callable[..., Any] | None = None,
        now: Callable[[], float] | None = None,
        cpu_count: int | None = None,
    ):
        self._process_iter = process_iter
        self._now = now or time.monotonic
        self._cpu_count = max(int(cpu_count or os.cpu_count() or 1), 1)
        self._last_cpu: dict[tuple[int, float | None], tuple[float, float]] = {}

    def sample(self, limit: int = 5) -> list[dict[str, Any]]:
        process_iter = self._process_iter or _psutil_process_iter
        timestamp = self._now()
        current_cache: dict[tuple[int, float | None], tuple[float, float]] = {}
        processes: list[dict[str, Any]] = []

        try:
            iterator = process_iter(
                attrs=["pid", "name", "create_time", "cpu_times", "memory_info"]
            )
        except TypeError:
            iterator = process_iter()
        except Exception:
            return []

        for process in iterator or []:
            info = getattr(process, "info", None)
            if not isinstance(info, dict):
                continue

            pid = _parse_int(info.get("pid"))
            name = _empty_to_none(info.get("name"))
            if pid is None or name is None:
                continue
            if _is_ignored_process(pid, name):
                continue

            create_time = _round_float2_or_none(info.get("create_time"))
            cpu_seconds = _process_cpu_seconds(info.get("cpu_times"))
            memory_mb = _memory_info_mb(info.get("memory_info"))
            cpu_percent = None
            key = (pid, create_time)
            if cpu_seconds is not None:
                previous = self._last_cpu.get(key)
                if previous is not None:
                    previous_time, previous_cpu_seconds = previous
                    elapsed = timestamp - previous_time
                    delta = cpu_seconds - previous_cpu_seconds
                    if elapsed > 0 and delta >= 0:
                        cpu_percent = round(
                            min(max((delta / elapsed) * 100.0 / self._cpu_count, 0.0), 100.0),
                            1,
                        )
                current_cache[key] = (timestamp, cpu_seconds)

            processes.append(
                {
                    "name": name,
                    "description": None,
                    "pid": pid,
                    "cpu_percent": cpu_percent,
                    "gpu_percent": None,
                    "memory_mb": memory_mb,
                    "memory_gb": round(memory_mb / 1024.0, 2) if memory_mb is not None else None,
                    "source": "psutil",
                }
            )

        processes = _aggregate_processes_by_name(processes)
        self._last_cpu = current_cache
        if any((item.get("cpu_percent") or 0) > 0 for item in processes):
            sort_key = lambda item: item["cpu_percent"] if item["cpu_percent"] is not None else -1
        else:
            sort_key = lambda item: item["memory_mb"] if item["memory_mb"] is not None else -1
        return sorted(processes, key=sort_key, reverse=True)[:limit]


def _psutil_process_iter(attrs: list[str]) -> Any:
    psutil = _optional_import("psutil")
    if psutil is None:
        return []
    try:
        return psutil.process_iter(attrs=attrs)
    except Exception:
        return []


def _process_cpu_seconds(cpu_times: Any) -> float | None:
    user = _parse_float(getattr(cpu_times, "user", None))
    system = _parse_float(getattr(cpu_times, "system", None))
    if user is None and system is None:
        return None
    return float(user or 0.0) + float(system or 0.0)


def _memory_info_mb(memory_info: Any) -> float | None:
    rss = _parse_counter_int(getattr(memory_info, "rss", None))
    return round(rss / (1024.0 * 1024.0), 1) if rss is not None else None


def _aggregate_processes_by_name(
    processes: list[dict[str, Any]], engines: dict[int, dict[str, float]] | None = None,
) -> list[dict[str, Any]]:
    grouped: dict[str, dict[str, Any]] = {}
    for process in processes:
        name = _empty_to_none(process.get("name"))
        if name is None:
            continue
        key = name.lower()
        group = grouped.get(key)
        if group is None:
            group = {
                "name": name,
                "description": process.get("description"),
                "pid": process.get("pid"),
                "cpu_percent": None,
                "gpu_percent": None,
                "memory_mb": None,
                "memory_gb": None,
                "source": process.get("source"),
            }
            grouped[key] = group

        if process.get("cpu_percent") is not None:
            group["cpu_percent"] = (group["cpu_percent"] or 0.0) + process["cpu_percent"]
        if engines is not None:
            # No GPU context means idle. A present PID with only invalid counters is unknown.
            counters = engines.get(process["pid"])
            if counters == {}:
                group["_incomplete"] = True
            else:
                totals = group.setdefault("_engines", {})
                for engine, value in (counters or {}).items():
                    totals[engine] = totals.get(engine, 0.0) + value
        if process.get("memory_mb") is not None:
            group["memory_mb"] = round(
                (group["memory_mb"] or 0.0) + float(process["memory_mb"]),
                1,
            )
            group["memory_gb"] = round(group["memory_mb"] / 1024.0, 2)

    for group in grouped.values():
        if group["cpu_percent"] is not None:
            group["cpu_percent"] = round(min(100.0, group["cpu_percent"]), 1)
        # Sum same-name PIDs on the same engine, then use the busiest engine.
        totals = group.pop("_engines", {})
        if engines is not None and not group.pop("_incomplete", False):
            group["gpu_percent"] = round(min(100.0, max(totals.values(), default=0.0)), 1)
    return list(grouped.values())


_PROCESS_SAMPLER = ProcessActivitySampler()


def _asr_module(args):
    flags = iter(args[1:])
    for arg in flags:
        if arg == "-m":
            return next(flags, "").split(".")[0] == "zh_asr"
        if not arg.startswith("-") or arg in {"-c", "--"}:
            break
        if arg in {"-W", "-X", "--check-hash-based-pycs"}:
            next(flags, None)
    return False


def _ai_kind(name, pid):
    name = name.casefold().removesuffix(".exe")
    if name in {"codex", "claude", "antigravity", "gemini", "ollama", "llama-server", "lm studio"}:
        return "agent"
    if name in {"whisper", "whisper-server", "whisper-cli"}:
        return "speech"
    if name in {"python", "pythonw"}:
        psutil = _optional_import("psutil")
        if psutil:
            try:
                process = psutil.Process(pid)
                args = process.cmdline()
                if _asr_module(args):
                    return "speech"
                if (len(args) >= 4 and args[-3] == "-c" and args[-1] == "--multiprocessing-fork"
                        and args[-2].startswith("from multiprocessing.spawn import spawn_main; spawn_main(")):
                    parent = process.parent()
                    if (parent and parent.name().casefold().removesuffix(".exe") in {"python", "pythonw"}
                            and _asr_module(parent.cmdline())):
                        return "speech"
            except (psutil.Error, OSError):
                pass
    return None


def summarize_ai_usage(processes, engines, dedicated):
    """Reuse the unranked PDH sample. Never substitute working set or whole-GPU memory."""
    if not processes:
        return None
    selected = {}
    for process in processes:
        pid = process["pid"]
        kind = _ai_kind(process["name"], pid)
        if kind:
            selected[pid] = kind, process["cpu_percent"]
    cpu = [value for _, value in selected.values() if value is not None]
    if selected and not cpu and not any(engines.get(pid) for pid in selected):
        return None
    load = sum(cpu)
    gpu = max((v for pid in selected for v in engines.get(pid, {}).values()), default=0)
    memory = []
    for instance, value in dedicated.items():
        match = re.match(r"pid_(\d+)_", instance)
        if match and int(match[1]) in selected and value is not None:
            memory.append(value)
    return {"busy": load >= 1 or gpu >= 3, "speech": any(k == "speech" for k, _ in selected.values()),
            "cpu_percent": round(min(load, 100), 1) if cpu else None,
            "vram_gb": round(sum(memory) / 1024**3, 1) if memory else None}


def read_top_processes(limit: int = 5) -> list[dict[str, Any]]:
    return _read_process_snapshot().get("top_processes", [])[:limit]


def _read_process_snapshot() -> dict[str, Any]:
    try:
        with open(TOP_PROCESSES_CACHE_PATH, "r", encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}

    if not isinstance(payload, dict) or payload.get("schema_version") != 1:
        return {}

    generated_at = _parse_float(payload.get("generated_at_unix_ms"))
    if generated_at is None:
        return {}
    age_seconds = (time.time() * 1000 - generated_at) / 1000.0
    if age_seconds < 0 or age_seconds > TOP_PROCESSES_HELPER_MAX_AGE_SECONDS:
        return {}

    processes = payload.get("processes")
    if not isinstance(processes, list):
        return {}

    normalized: list[dict[str, Any]] = []
    for process in processes:
        if not isinstance(process, dict):
            continue
        name = _empty_to_none(process.get("name"))
        if name is None:
            continue
        memory_mb = _round_float_or_none(process.get("memory_mb"))
        normalized.append(
            {
                "name": name,
                "description": process.get("description"),
                "pid": _parse_int(process.get("pid")),
                "cpu_percent": _round_float_or_none(process.get("cpu_percent")),
                "gpu_percent": _round_float_or_none(process.get("gpu_percent")),
                "memory_mb": memory_mb,
                "memory_gb": _round_float2_or_none(process.get("memory_gb"))
                if process.get("memory_gb") is not None
                else (round(memory_mb / 1024.0, 2) if memory_mb is not None else None),
                "source": _empty_to_none(process.get("source")) or "top_processes_helper",
            }
        )

    usage = payload.get("ai_usage")
    ai = None
    if isinstance(usage, dict) and isinstance(usage.get("busy"), bool):
        ai = {"busy": usage["busy"], "speech": usage.get("speech") is True,
              "cpu_percent": _round_float_or_none(usage.get("cpu_percent")),
              "vram_gb": _round_float_or_none(usage.get("vram_gb"))}
    return {"top_processes": normalized[:3], "ai_usage": ai}


def _start_top_processes_refresh_locked(limit: int) -> None:
    global _top_processes_refreshing

    if _top_processes_refreshing:
        return
    _top_processes_refreshing = True
    thread = threading.Thread(target=_refresh_top_processes_cache, args=(limit,), daemon=True)
    thread.start()


def _refresh_top_processes_cache(limit: int = 5) -> None:
    global _top_processes_cache_expires_at, _top_processes_cache_limit, _top_processes_cache_value, _top_processes_refreshing

    try:
        psutil_processes = _PROCESS_SAMPLER.sample(limit)
        processes = psutil_processes if psutil_processes else _read_top_processes_tasklist(limit)
    except Exception:
        processes = []

    with _top_processes_cache_lock:
        _top_processes_cache_value = [dict(process) for process in processes]
        _top_processes_cache_limit = limit
        _top_processes_cache_expires_at = time.monotonic() + TOP_PROCESSES_CACHE_TTL_SECONDS
        _top_processes_refreshing = False


def _reset_top_processes_cache_for_tests() -> None:
    global _top_processes_cache_expires_at, _top_processes_cache_limit, _top_processes_cache_value, _top_processes_refreshing

    with _top_processes_cache_lock:
        _top_processes_cache_value = None
        _top_processes_cache_expires_at = 0.0
        _top_processes_cache_limit = 0
        _top_processes_refreshing = False


def _read_top_processes_tasklist(limit: int = 5) -> list[dict[str, Any]]:
    if os.name != "nt":
        return []

    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        result = subprocess.run(
            ["tasklist", "/FO", "CSV", "/NH"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=2,
            creationflags=creationflags,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []

    if result.returncode != 0:
        return []

    processes: list[dict[str, Any]] = []
    for row in csv.reader(result.stdout.splitlines()):
        if len(row) < 5:
            continue
        memory_kb = _parse_memory_kb(row[4])
        pid = _parse_int(row[1])
        name = row[0]
        if pid is not None and _is_ignored_process(pid, name):
            continue
        processes.append(
            {
                "name": name,
                "pid": pid,
                "cpu_percent": None,
                "gpu_percent": None,
                "memory_mb": round(memory_kb / 1024, 1) if memory_kb is not None else None,
            }
        )

    return sorted(
        processes,
        key=lambda item: item["memory_mb"] if item["memory_mb"] is not None else -1,
        reverse=True,
    )[:limit]


def _parse_memory_kb(value: str) -> int | None:
    digits = "".join(ch for ch in value if ch.isdigit())
    return int(digits) if digits else None


def _is_ignored_process(pid: int, name: str) -> bool:
    normalized = name.strip().lower()
    return pid == 0 or normalized in {"system idle process", "idle"}


def _parse_int(value: str) -> int | None:
    try:
        return int(value)
    except ValueError:
        return None


def _bytes_to_gb(value: int) -> float:
    return round(value / (1024**3), 2)


def _snapshot_unavailable(error: Exception | None = None) -> dict[str, Any]:
    snapshot = empty_snapshot()
    snapshot["alert"].update(level="warn", message="数据暂不可用")
    now = utc_now_iso()
    snapshot["time"] = now
    snapshot["health"].update(status="degraded", generated_at=now)
    if error is not None:
        snapshot["health"]["errors"] = [{"component": "snapshot", "error": f"{type(error).__name__}: {error}"}]
    return snapshot


def _json_body(payload: dict[str, Any], *, public: bool = False) -> bytes:
    return json.dumps(payload, ensure_ascii=public, allow_nan=False, separators=(",", ":")).encode("utf-8")


_SampleResult = tuple[float, Any, str | None]


class _MetricSource:
    def __init__(self, name: str, read: Callable[[], Any], stop: threading.Event):
        self.latest: _SampleResult | None = None
        threading.Thread(target=self._run, args=(read, stop), name=f"turzx-source-{name}", daemon=True).start()

    def _run(self, read: Callable[[], Any], stop: threading.Event) -> None:
        if read is read_fps_snapshot and TIMEAUDIT_DSN:
            # The existing FPS worker owns both the socket and its event loop.
            with asyncio.Runner() as runner:
                _timeaudit_worker.runner = runner
                try:
                    self._sample(read, stop, runner)
                finally:
                    # Runner cancels pending refreshes, which close their own connection.
                    conn = getattr(_timeaudit_worker, "conn", None)
                    if conn is not None and _timeaudit_worker.task.done():
                        runner.run(_close_timeaudit(conn))
        else:
            self._sample(read, stop)

    def _sample(self, read: Callable[[], Any], stop: threading.Event, runner=None) -> None:
        while not stop.is_set():
            started = time.monotonic()
            try:
                value, error = read(), None
            except Exception as exc:
                value, error = None, f"{type(exc).__name__}: {exc}"
            self.latest = (time.monotonic(), value, error)
            delay = max(0.0, SNAPSHOT_INTERVAL_SECONDS - (time.monotonic() - started))
            if runner is not None:
                runner.run(asyncio.sleep(delay))
            else:
                stop.wait(delay)


@dataclass(frozen=True)
class _PublishedSnapshot:
    payload: dict[str, Any]
    body: bytes
    stale_body: bytes
    public_body: bytes
    completed_at: float


class SnapshotSampler:
    """Publish one complete generation for readers, with no I/O on their path."""

    def __init__(self) -> None:
        self._stop = threading.Event()
        self._files_ready = threading.Event()
        cold = _snapshot_unavailable()
        cold_body = _json_body(cold)
        self._public_unavailable = _json_body(public_telemetry_projection({}, {}), public=True)
        self._latest = _PublishedSnapshot(
            cold, cold_body, cold_body,
            _json_body(public_telemetry_projection({"status": "connecting"}, {}), public=True),
            time.monotonic(),
        )

    def start(self) -> None:
        threading.Thread(target=self._run, name="turzx-snapshot-sampler", daemon=True).start()
        threading.Thread(target=self._publish_files, name="turzx-snapshot-files", daemon=True).start()

    def close(self) -> None:
        self._stop.set()
        self._files_ready.set()

    def read_snapshot(self) -> bytes:
        latest = self._latest
        if time.monotonic() - latest.completed_at > SNAPSHOT_MAX_AGE_SECONDS:
            return latest.stale_body
        return latest.body

    def read_public(self) -> bytes:
        latest = self._latest
        if time.monotonic() - latest.completed_at > SNAPSHOT_MAX_AGE_SECONDS:
            return self._public_unavailable
        return latest.public_body

    def read_health(self) -> dict[str, Any]:
        latest = self._latest
        return {
            "status": "ok", "service": "turzx-metrics", "process_id": os.getpid(),
            "sequence": latest.payload["sequence"],
            "sample_age_seconds": round(time.monotonic() - latest.completed_at, 3),
        }

    def _run(self) -> None:
        started = last_sample = time.monotonic()
        collectors = _snapshot_collectors(nonblocking_gpu=True)
        # The dedicated latency worker supplies both views, independent of rate collection.
        if collectors.get("network") is read_network_snapshot:
            collectors["network"] = _NETWORK_SAMPLER.sample_rates
        sources = {
            key: _MetricSource(key, read, self._stop)
            for key, read in {
                **collectors, "lhm": read_lhm_sensor_snapshot, "settings": _read_display_settings,
                "latency": _NETWORK_SAMPLER.sample_latency, "dpc": _DPC_TIME_SAMPLER.sample_observation,
            }.items()
        }
        while not self._stop.is_set():
            tick = time.monotonic()
            samples = {key: source.latest for key, source in sources.items()}
            newest = max((sample[0] for key, sample in samples.items() if key != "settings" and sample), default=started)
            if newest > last_sample:
                try:
                    self._publish(collectors, samples, started)
                    last_sample = newest
                except Exception as exc:
                    warnings.warn(f"Snapshot publication failed: {type(exc).__name__}: {exc}")
            self._stop.wait(max(0.0, SNAPSHOT_INTERVAL_SECONDS - (time.monotonic() - tick)))

    def _publish(
        self, collectors: dict[str, Callable[[], Any]], samples: dict[str, _SampleResult | None], started: float,
    ) -> None:
        values, errors = {}, []
        now = time.monotonic()
        for key, sample in samples.items():
            completed_at, value, error = sample if sample is not None else (started, None, None)
            if now - completed_at > SNAPSHOT_MAX_AGE_SECONDS:
                error = "采集超时"
            if error:
                errors.append({"component": key, "error": error})
            elif sample is not None:
                if key == "gpu" and value.get("sample_age_seconds") is not None:
                    value = _gpu_with_age(value, value["sample_age_seconds"] + (now - completed_at))
                values[key] = value
        dpc = values.get("dpc", {})
        if "network" in collectors:
            rates = values.get("network") or empty_snapshot()["network"]
            values["network"] = _with_panel_latency(rates, values.get("latency", {}))
        snapshot = _assemble_snapshot(
            {key: values[key] for key in collectors if key in values}, errors, values.get("lhm", {}),
            values.get("settings", (DEFAULT_DISPLAY_TZINFO, None)), dpc.get("dpc_usage_percent"),
        )
        warning = "采集已中断 · 显示上次数据"
        stale = dict(
            snapshot, alert={"level": "warn", "message": warning, "items": []},
            health=dict(snapshot["health"], status="degraded", detail=warning),
        )
        self._latest = _PublishedSnapshot(
            snapshot, _json_body(snapshot), _json_body(stale),
            _json_body(public_telemetry_projection(values.get("latency", {}), dpc), public=True),
            time.monotonic(),
        )
        self._files_ready.set()

    def _publish_files(self) -> None:
        previous = None
        while not self._stop.is_set():
            self._files_ready.wait()
            self._files_ready.clear()
            latest = self._latest
            if not self._stop.is_set() and latest is not previous:
                previous = latest
                try:
                    _publish_snapshot_files(latest.payload)
                except Exception as exc:
                    warnings.warn(f"Snapshot file publication failed: {type(exc).__name__}: {exc}")


def make_handler(
    snapshot_provider: Callable[[], dict[str, Any] | bytes],
    public_provider: Callable[[], dict[str, Any] | bytes] | None = None,
    health_provider: Callable[[], dict[str, Any]] | None = None,
) -> type[BaseHTTPRequestHandler]:
    class SnapshotHandler(BaseHTTPRequestHandler):
        server_version = "TURZXMetricsAgent/1.0"

        def do_GET(self) -> None:
            path = urlsplit(self.path).path
            if path == "/health":
                self._send_json(health_provider() if health_provider else {"status": "ok", "service": "turzx-metrics"})
                return
            if path == "/public-telemetry":
                try:
                    payload = (public_provider or read_public_telemetry)()
                except Exception:
                    payload = public_telemetry_projection({}, {})
                self._send_json(payload, public=True)
                return
            if path != "/snapshot":
                self.send_error(404, "Not Found")
                return

            try:
                payload = snapshot_provider()
            except Exception as exc:
                payload = _snapshot_unavailable(exc)
            self._send_json(payload)

        def _send_json(self, payload: dict[str, Any] | bytes, *, public: bool = False) -> None:
            body = payload if isinstance(payload, bytes) else _json_body(payload, public=public)
            try:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (ConnectionError, TimeoutError):
                # A cancelled reader has no effect on the already published snapshot.
                pass

        def log_message(self, format: str, *args: Any) -> None:
            return

    return SnapshotHandler


def create_server(
    host: str = DEFAULT_HOST,
    port: int = DEFAULT_PORT,
    snapshot_provider: Callable[[], dict[str, Any]] | None = None,
) -> ThreadingHTTPServer:
    try:
        listen_address = ipaddress.ip_address(host)
    except ValueError as exc:
        raise ValueError("Metrics listen host must be a numeric loopback address") from exc
    if not listen_address.is_loopback:
        raise ValueError("Metrics listen host must be a loopback address")

    sampler = SnapshotSampler() if snapshot_provider is None else None
    handler = (
        make_handler(snapshot_provider) if sampler is None
        else make_handler(sampler.read_snapshot, sampler.read_public, sampler.read_health)
    )

    class MetricsHTTPServer(ThreadingHTTPServer):
        # On Windows SO_REUSEADDR may route requests to a dying earlier server.
        # Never replace a listener implicitly. A configuration change is explicit.
        allow_reuse_address = os.name != "nt"
        address_family = socket.AF_INET6 if listen_address.version == 6 else socket.AF_INET

        def server_bind(self) -> None:
            if os.name == "nt":
                self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            super().server_bind()

        def server_close(self) -> None:
            if sampler is not None:
                sampler.close()
            super().server_close()

    server = MetricsHTTPServer((host, port), handler)
    if sampler is not None:
        sampler.start()
    return server


def run_server(host: str = DEFAULT_HOST, port: int = DEFAULT_PORT) -> None:
    server = create_server(host, port)
    print(f"TURZX metrics agent listening on http://{host}:{port}/snapshot")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="TURZX side screen metrics agent")
    metrics = _load_config().get("metrics", {})
    parser.add_argument("--host", default=metrics.get("listenHost", DEFAULT_HOST))
    parser.add_argument("--port", type=int, default=metrics.get("listenPort", DEFAULT_PORT))
    args = parser.parse_args(argv)

    run_server(args.host, args.port)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
