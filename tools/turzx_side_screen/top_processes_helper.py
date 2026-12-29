from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import re
import time
from typing import Any

import metrics_agent


DEFAULT_INTERVAL_SECONDS = 3.0
MIN_LOOP_SLEEP_SECONDS = 0.2
SCHEMA_VERSION = 1


class _CounterItem(ctypes.Structure):
    _fields_ = [("name", wintypes.LPWSTR), ("value", metrics_agent._PdhFmtCounterValue)]


class _AppCounters(metrics_agent.WindowsPdhPercentSampler):
    COUNTER_PATH = r"\GPU Engine(*)\Utilization Percentage"

    def _values(self, counter, flags=0):
        size, count = wintypes.DWORD(), wintypes.DWORD()
        get = self._pdh.PdhGetFormattedCounterArrayW
        args = counter, self.PDH_FMT_DOUBLE | flags, ctypes.byref(size), ctypes.byref(count)
        if get(*args, None) & 0xffffffff != 0x800007D2:  # PDH_MORE_DATA
            return {}
        buffer = ctypes.create_string_buffer(size.value)
        if get(*args, buffer):
            return {}
        return {i.name: i.value.double_value if i.value.status in (0, 1) else None
                for i in (_CounterItem * count.value).from_buffer(buffer)}

    def sample(self, limit):
        # One English-path query covers all PIDs over the same 3-second interval.
        self.ai_usage = None
        if not self._initialized:
            if not self._initialize_windows_counter():
                return []
            self._cpu, self._rss = ctypes.c_void_p(), ctypes.c_void_p()
            for counter, name in ((self._cpu, "% Processor Time"), (self._rss, "Working Set")):
                path = rf"\Process V2(*)\{name}"
                if self._pdh.PdhAddEnglishCounterW(self._query, path, 0, ctypes.byref(counter)):
                    self.close()
                    return []
            self._vram = ctypes.c_void_p()
            if self._pdh.PdhAddEnglishCounterW(self._query, r"\GPU Process Memory(*)\Dedicated Usage",
                                               0, ctypes.byref(self._vram)):
                self._vram = None
            if self._pdh.PdhCollectQueryData(self._query):
                self.close()
            return []
        if self._pdh.PdhCollectQueryData(self._query):
            self.close()
            return []
        engines: dict[int, dict[str, float]] = {}
        for instance, value in self._values(self._counter).items():
            match = re.match(r"pid_(\d+)_(luid_.+?_phys_\d+_eng_\d+)_", instance)
            if match:
                by_engine = engines.setdefault(int(match[1]), {})
                if value is not None:
                    by_engine[match[2]] = value
        if not any(engines.values()):
            return []

        rss = self._values(self._rss)
        logical = os.cpu_count() or 1
        processes = []
        for instance, cpu in self._values(self._cpu, 0x8000).items():  # PDH_FMT_NOCAP100
            name, _, pid = instance.rpartition(":")
            if not pid.isdigit() or metrics_agent._is_ignored_process(int(pid), name):
                continue
            memory = rss.get(instance)
            processes.append({"name": name, "pid": int(pid),
                              "cpu_percent": cpu / logical if cpu is not None else None,
                              "memory_mb": memory / (1024 * 1024) if memory is not None else None})
        apps = metrics_agent._aggregate_processes_by_name(processes, engines)
        dedicated = self._values(self._vram) if self._vram else {}
        self.ai_usage = metrics_agent.summarize_ai_usage(processes, engines, dedicated)
        ranked = [app for app in apps if app["cpu_percent"] is not None and app["gpu_percent"] is not None]
        ranked.sort(key=lambda app: (app["cpu_percent"] + app["gpu_percent"]) / 2, reverse=True)
        for app in ranked[:limit]:
            path = metrics_agent._process_image_path(app["pid"])
            if path and Path(path).stem.casefold() == app["name"].casefold():
                app["name"] = Path(path).name
        return ranked[:limit]


_PROCESS_SAMPLER = _AppCounters()


def default_cache_path() -> Path:
    return Path(__file__).resolve().parent / "out" / "top-processes.json"


def collect_top_processes(limit: int = 3) -> list[dict[str, Any]]:
    processes = _PROCESS_SAMPLER.sample(min(limit, 3))
    normalized: list[dict[str, Any]] = []
    for process in processes[:limit]:
        item = dict(process)
        item["source"] = "top_processes_helper"
        normalized.append(item)
    return normalized


def write_cache_atomic(
    cache_path: str | os.PathLike[str],
    processes: list[dict[str, Any]],
    generated_at_unix_ms: int | None = None,
    *, ai_usage: dict[str, Any] | None = None,
) -> None:
    target = Path(cache_path)
    target.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "schema_version": SCHEMA_VERSION,
        "generated_at_unix_ms": int(generated_at_unix_ms if generated_at_unix_ms is not None else time.time() * 1000),
        "processes": processes,
        "ai_usage": ai_usage,
    }
    temp = target.with_name(target.name + ".tmp")
    temp.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(temp, target)


def _loop_sleep_seconds(started_monotonic: float, finished_monotonic: float, interval_seconds: float) -> float:
    elapsed_seconds = max(0.0, finished_monotonic - started_monotonic)
    return max(MIN_LOOP_SLEEP_SECONDS, interval_seconds - elapsed_seconds)


def run_loop(cache_path: Path, interval_seconds: float, limit: int) -> None:
    while True:
        started = time.monotonic()
        try:
            write_cache_atomic(cache_path, collect_top_processes(limit), ai_usage=_PROCESS_SAMPLER.ai_usage)
        except Exception:
            # Keep the side screen alive; the main agent will use the previous cache.
            pass
        time.sleep(_loop_sleep_seconds(started, time.monotonic(), max(interval_seconds, MIN_LOOP_SLEEP_SECONDS)))


def main() -> int:
    parser = argparse.ArgumentParser(description="Write TURZX top-process cache JSON.")
    parser.add_argument("--cache-path", default=str(default_cache_path()))
    parser.add_argument("--interval-seconds", type=float, default=DEFAULT_INTERVAL_SECONDS)
    parser.add_argument("--limit", type=int, default=3)
    parser.add_argument("--once", action="store_true")
    args = parser.parse_args()

    cache_path = Path(args.cache_path)
    if args.once:
        collect_top_processes(args.limit)
        time.sleep(args.interval_seconds)
        write_cache_atomic(cache_path, collect_top_processes(args.limit), ai_usage=_PROCESS_SAMPLER.ai_usage)
        return 0

    run_loop(cache_path, args.interval_seconds, args.limit)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
