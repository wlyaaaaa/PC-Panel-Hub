import asyncio
import gc
import json
from contextlib import ExitStack
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))

import metrics_agent


REQUIRED_SNAPSHOT_KEYS = {
    "schema_version",
    "palette",
    "timestamp_unix_ms",
    "sequence",
    "time",
    "weather",
    "alert",
    "foreground_app",
    "cpu",
    "gpu",
    "fps",
    "memory",
    "disks",
    "physical_disks",
    "network",
    "top_processes",
    "ai_usage",
    "health",
    "trust",
}


class MetricsAgentTests(unittest.TestCase):
    def setUp(self):
        trust_log_patcher = patch.object(metrics_agent, "_maybe_write_data_trust_log")
        trust_log_patcher.start()
        self.addCleanup(trust_log_patcher.stop)
        # A real refresh from a previous snapshot test can publish into the next test's fake clock.
        sensor_refresh = patch.object(metrics_agent, "_start_lhm_sensor_refresh_locked")
        sensor_refresh.start()
        self.addCleanup(sensor_refresh.stop)
        if hasattr(metrics_agent, "_reset_gpu_cache_for_tests"):
            metrics_agent._reset_gpu_cache_for_tests()
        if hasattr(metrics_agent, "_reset_lhm_cache_for_tests"):
            metrics_agent._reset_lhm_cache_for_tests()
        if hasattr(metrics_agent, "_reset_physical_disk_cache_for_tests"):
            metrics_agent._reset_physical_disk_cache_for_tests()
        if hasattr(metrics_agent, "_reset_weather_cache_for_tests"):
            metrics_agent._reset_weather_cache_for_tests()

    def test_build_snapshot_has_stable_schema(self):
        fake_disk = {
            "drive": "C:\\",
            "label": "Windows",
            "used_percent": 50.0,
            "free_gb": 10.0,
            "total_gb": 20.0,
            "drive_type": "fixed",
        }

        with (
            patch.object(
                metrics_agent,
                "read_weather_snapshot",
                return_value=metrics_agent.empty_snapshot()["weather"],
            ),
            patch.object(metrics_agent, "enumerate_disks", return_value=[fake_disk]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(
                metrics_agent,
                "read_network_snapshot",
                return_value=metrics_agent.empty_snapshot()["network"],
            ),
            patch.object(
                metrics_agent,
                "read_foreground_app",
                return_value=metrics_agent.empty_snapshot()["foreground_app"],
            ),
        ):
            snapshot = metrics_agent.build_snapshot()

        self.assertEqual(REQUIRED_SNAPSHOT_KEYS, set(snapshot.keys()))
        self.assertEqual(1, snapshot["schema_version"])
        self.assertIsInstance(snapshot["timestamp_unix_ms"], int)
        self.assertIsInstance(snapshot["sequence"], int)
        self.assertIsInstance(snapshot["disks"], list)
        self.assertIsInstance(snapshot["top_processes"], list)
        self.assertIsInstance(snapshot["health"], dict)
        self.assertIn("status", snapshot["health"])
        self.assertIsInstance(snapshot["trust"], dict)
        self.assertIn("score", snapshot["trust"])
        self.assertIn("items", snapshot["trust"])

    def test_build_snapshot_serializes_shared_sampler_state(self):
        state_lock = threading.Lock()
        first_entered = threading.Event()
        release_collectors = threading.Event()
        state = {"active": 0, "calls": 0, "peak": 0}
        errors = []

        def blocking_build(*, nonblocking_gpu=False):
            with state_lock:
                state["active"] += 1
                state["calls"] += 1
                state["peak"] = max(state["peak"], state["active"])
                if state["calls"] == 1:
                    first_entered.set()
            release_collectors.wait(timeout=1.0)
            with state_lock:
                state["active"] -= 1
            return {}

        def build_in_thread():
            try:
                metrics_agent.build_snapshot()
            except Exception as exc:
                errors.append(exc)

        with patch.object(
            metrics_agent,
            "_build_snapshot_unlocked",
            side_effect=blocking_build,
        ):
            first = threading.Thread(target=build_in_thread)
            second = threading.Thread(target=build_in_thread)
            try:
                first.start()
                self.assertTrue(first_entered.wait(timeout=1.0))
                second.start()
                time.sleep(0.05)
            finally:
                release_collectors.set()
                if first.ident is not None:
                    first.join(timeout=2.0)
                if second.ident is not None:
                    second.join(timeout=2.0)

        self.assertFalse(first.is_alive())
        self.assertFalse(second.is_alive())
        self.assertEqual([], errors)
        self.assertEqual(2, state["calls"])
        self.assertEqual(1, state["peak"])

    def test_data_trust_scores_missing_fallback_sources_lower(self):
        snapshot = metrics_agent.empty_snapshot()
        snapshot["weather"]["source"] = "fallback"
        snapshot["weather"]["temperature_celsius"] = None
        snapshot["cpu"]["source"] = "fallback"
        snapshot["cpu"]["usage_percent"] = None
        snapshot["gpu"]["source"] = "fallback"
        snapshot["gpu"]["usage_percent"] = None
        snapshot["network"]["download_bytes_per_second"] = 1024
        snapshot["network"]["upload_bytes_per_second"] = 2048
        snapshot["network"]["ping_ms"] = None
        snapshot["top_processes"] = []
        snapshot["health"]["errors"] = [{"component": "gpu", "error": "probe failed"}]

        trust = metrics_agent.build_trust_snapshot(snapshot)

        self.assertLess(trust["score"], 75)
        self.assertEqual("warn", trust["level"])
        self.assertGreaterEqual(trust["missing_count"], 3)
        self.assertIn(trust["worst_component"], {"cpu", "gpu", "weather", "apps"})

    def test_data_trust_scores_live_sources_higher(self):
        snapshot = metrics_agent.empty_snapshot()
        snapshot["weather"].update(
            {
                "source": "weather_shim",
                "city": "Test City",
                "temperature_celsius": 31,
                "condition": "晴",
                "updated_at": "2026-07-05T08:20:00+08:00",
            }
        )
        snapshot["cpu"].update(
            {
                "source": "windows_api+lhm",
                "usage_percent": 37.0,
                "temperature_celsius": 63.0,
                "power_watts": 145.0,
                "clock_mhz": 5557.0,
                "core_voltage": 1.27,
            }
        )
        snapshot["gpu"].update(
            {
                "source": "nvml+lhm",
                "usage_percent": 18.0,
                "temperature_celsius": 54.0,
                "power_watts": 154.0,
                "core_clock_mhz": 2835.0,
                "memory_clock_mhz": 16401.0,
                "core_voltage": 1.0,
            }
        )
        snapshot["fps"].update(
            {
                "source": "presentmon",
                "status": "active",
                "current": 144.0,
                "frame_time_ms": 6.9,
            }
        )
        snapshot["memory"].update(
            {
                "source": "psutil+nvml",
                "ram_usage_percent": 34.0,
                "vram_usage_percent": 14.0,
            }
        )
        snapshot["disks"] = [{"drive": "C:\\", "used_percent": 44.0, "free_gb": 120.0, "total_gb": 512.0}]
        snapshot["physical_disks"] = [
            {
                "device_id": "1",
                "used_percent": 44.0,
                "source": "win32_cim+psutil",
            }
        ]
        snapshot["network"].update(
            {
                "source": "stdlib+ping",
                "download_bytes_per_second": 1024,
                "upload_bytes_per_second": 2048,
                "ping_ms": 18.0,
                "jitter_ms": 2.0,
                "packet_loss_percent": 0.0,
            }
        )
        snapshot["top_processes"] = [{"name": "Typora.exe", "cpu_percent": 8.0, "memory_mb": 512.0}]

        trust = metrics_agent.build_trust_snapshot(snapshot)

        self.assertGreaterEqual(trust["score"], 90)
        self.assertEqual("ok", trust["level"])
        self.assertEqual(0, trust["missing_count"])
        self.assertEqual("ok", trust["items"][0]["status"])

    def test_data_trust_marks_lhm_stale_cpu_gpu_and_disks(self):
        cpu = {
            "source": "win32_getsystemtimes+lhm_stale",
            "usage_percent": 20.0,
            "temperature_celsius": 60.0,
            "power_watts": 100.0,
            "clock_mhz": 1734.0,
            "core_voltage": 1.2,
        }
        gpu = {
            "source": "nvml+lhm_stale",
            "usage_percent": 15.0,
            "temperature_celsius": 50.0,
            "power_watts": 120.0,
            "core_clock_mhz": 2500.0,
            "memory_clock_mhz": 16000.0,
            "core_voltage": 0.95,
        }
        disks = [
            {
                "device_id": "1",
                "used_percent": 50.0,
                "source": "win32_cim+psutil+lhm_stale",
            }
        ]

        items = [
            metrics_agent._trust_cpu(cpu),
            metrics_agent._trust_gpu(gpu),
            metrics_agent._trust_disks(disks),
        ]

        self.assertEqual(["stale", "stale", "stale"], [item["status"] for item in items])
        self.assertEqual([85, 85, 85], [item["score"] for item in items])

    def test_build_snapshot_warns_for_stale_hardware(self):
        collectors = {
            "weather": "read_weather_snapshot", "foreground_app": "read_foreground_app",
            "cpu": "read_cpu_snapshot", "gpu": "read_gpu_snapshot", "fps": "read_fps_snapshot",
            "memory": "read_memory_snapshot", "disks": "enumerate_disks",
            "physical_disks": "read_physical_disks", "network": "read_network_snapshot",
            "_apps": "_read_process_snapshot",
        }
        for cpu_stale, gpu_stale, fps_error in ((True, False, False), (False, True, False), (True, True, False), (False, False, False), (True, True, True)):
            with self.subTest(cpu=cpu_stale, gpu=gpu_stale, fps_error=fps_error), ExitStack() as stack:
                fake = metrics_agent.empty_snapshot()
                fake["_apps"] = {}
                fake["cpu"].update(source="windows_api", status="ok", usage_percent=20.0)
                fake["gpu"].update(source="nvml", status="stale" if gpu_stale else "ok", usage_percent=15.0, temperature_celsius=50.0)
                fake["physical_disks"] = [{"source": "win32_cim+lhm_stale", "used_percent": 50.0}]
                fake["fps"].update(status="error" if fps_error else "idle", detail="synthetic FPS failure")
                for key, function in collectors.items():
                    stack.enter_context(patch.object(metrics_agent, function, return_value=fake[key]))
                lhm = {"status": "stale", "cpu_temperature_celsius": 60.0, "cpu_power_watts": 100.0} if cpu_stale else {}
                stack.enter_context(patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value=lhm))
                stack.enter_context(patch.object(metrics_agent, "_DPC_TIME_SAMPLER", SimpleNamespace(sample=lambda: None)))
                stack.enter_context(patch.object(metrics_agent, "_configured_refresh_interval_seconds", return_value=1.0))
                snapshot = metrics_agent.build_snapshot()
                stale = [item["label"] for item in snapshot["trust"]["items"] if item["component"] in {"cpu", "gpu"} and item["status"] == "stale"]
                self.assertEqual((["CPU"] if cpu_stale else []) + (["GPU"] if gpu_stale else []), stale)
                message = "采集异常 1 项" if fps_error else "/".join(stale) + "部分指标为上次数据" if stale else "系统正常"
                self.assertEqual("warn" if stale or fps_error else "ok", snapshot["alert"]["level"])
                self.assertEqual(message, snapshot["alert"]["message"])
                self.assertEqual("degraded" if fps_error else "ok", snapshot["health"]["status"])
                self.assertEqual([{"component": "fps", "error": "synthetic FPS failure"}] if fps_error else [], snapshot["health"]["errors"])
                self.assertEqual(20.0, snapshot["cpu"]["usage_percent"])
                self.assertEqual("ok", snapshot["cpu"]["status"])
                self.assertEqual(60.0 if cpu_stale else None, snapshot["cpu"]["temperature_celsius"])
                self.assertEqual(15.0, snapshot["gpu"]["usage_percent"])
                self.assertEqual(50.0, snapshot["gpu"]["temperature_celsius"])
                self.assertEqual(metrics_agent.build_trust_snapshot(snapshot), snapshot["trust"])

    def test_lhm_warning_uses_age_of_last_success_without_hiding_other_failures(self):
        metrics_agent._lhm_cache_value = {
            "cpu_temperature_celsius": 58.0,
            "gpu_core_voltage": 0.95,
        }
        metrics_agent._lhm_last_success_at = 100.0
        values = {
            "cpu": {"source": "pdh_processor_utility", "usage_percent": 20.0},
            "gpu": {"source": "nvml", "usage_percent": 15.0},
            "fps": {"status": "idle"},
        }
        cases = (
            (1.25, False, "系统正常", "stale", 58.0),
            (2.25, False, "系统正常", "stale", 58.0),
            (2.25, True, "GPU部分指标为上次数据", "stale", 58.0),
            (3.00, False, "CPU/GPU部分指标为上次数据", "stale", 58.0),
            (21.0, False, "采集异常 1 项", "warn", None),
        )
        for age, gpu_failed, message, cpu_trust, cpu_temp in cases:
            with (
                self.subTest(age=age, gpu_failed=gpu_failed),
                patch.object(metrics_agent.time, "monotonic", return_value=100.0 + age),
                patch.object(metrics_agent, "_start_lhm_sensor_refresh_locked"),
            ):
                values["gpu"]["status"] = "stale" if gpu_failed else "ok"
                snapshot = metrics_agent._assemble_snapshot(
                    values, [], metrics_agent.read_lhm_sensor_snapshot(),
                    (metrics_agent.DEFAULT_DISPLAY_TZINFO, 1.0), None,
                )
                self.assertEqual(message, snapshot["alert"]["message"])
                self.assertEqual(cpu_trust, snapshot["trust"]["items"][0]["status"])
                self.assertEqual(cpu_temp, snapshot["cpu"].get("temperature_celsius"))

    def test_data_trust_log_writes_jsonl_summary(self):
        trust = {
            "score": 82,
            "level": "warn",
            "worst_component": "fps",
            "missing_count": 1,
            "fallback_count": 0,
            "items": [{"component": "fps", "status": "idle", "score": 70}],
        }

        with tempfile.TemporaryDirectory() as temp_dir:
            log_path = Path(temp_dir) / "data-trust-test.jsonl"
            metrics_agent.write_data_trust_log(log_path, trust, timestamp_unix_ms=123456)

            payload = json.loads(log_path.read_text(encoding="utf-8").strip())
        self.assertEqual(123456, payload["timestamp_unix_ms"])
        self.assertEqual(82, payload["score"])
        self.assertEqual("fps", payload["worst_component"])
        self.assertEqual(1, payload["missing_count"])

    def test_data_trust_log_rotates_before_exceeding_size_cap(self):
        trust = {
            "score": 82,
            "level": "warn",
            "worst_component": "fps",
            "items": [{"component": "fps", "status": "idle", "score": 70}],
        }

        with tempfile.TemporaryDirectory() as temp_dir:
            log_path = Path(temp_dir) / "data-trust.jsonl"
            metrics_agent.write_data_trust_log(
                log_path,
                trust,
                timestamp_unix_ms=1,
                max_bytes=350,
                backup_count=2,
            )
            metrics_agent.write_data_trust_log(
                log_path,
                trust,
                timestamp_unix_ms=2,
                max_bytes=350,
                backup_count=2,
            )
            metrics_agent.write_data_trust_log(
                log_path,
                trust,
                timestamp_unix_ms=3,
                max_bytes=350,
                backup_count=2,
            )

            self.assertTrue(log_path.exists())
            self.assertTrue(Path(f"{log_path}.1").exists())
            self.assertLessEqual(log_path.stat().st_size, 350)
            self.assertLessEqual(Path(f"{log_path}.1").stat().st_size, 350)

    def test_data_trust_log_discards_preexisting_oversized_generation(self):
        trust = {
            "score": 100,
            "level": "ok",
            "items": [],
        }

        with tempfile.TemporaryDirectory() as temp_dir:
            log_path = Path(temp_dir) / "data-trust.jsonl"
            log_path.write_bytes(b"x" * 4096)
            Path(f"{log_path}.1").write_bytes(b"y" * 4096)

            metrics_agent.write_data_trust_log(
                log_path,
                trust,
                timestamp_unix_ms=1,
                max_bytes=350,
                backup_count=2,
            )

            retained = list(Path(temp_dir).glob("data-trust.jsonl*"))
            self.assertTrue(retained)
            self.assertTrue(all(path.stat().st_size <= 350 for path in retained))

    def test_display_time_uses_configured_china_timezone(self):
        value = metrics_agent.display_time_iso_from_utc(
            metrics_agent.dt.datetime(2026, 7, 4, 20, 25, 30, tzinfo=metrics_agent.dt.timezone.utc),
            "Asia/Shanghai",
        )

        self.assertEqual("2026-07-05T04:25:30+08:00", value)

    def test_enumerate_disks_returns_expected_structure(self):
        disks = metrics_agent.enumerate_disks()

        self.assertIsInstance(disks, list)
        self.assertGreaterEqual(len(disks), 1)
        for disk in disks:
            self.assertEqual(
                {
                    "drive",
                    "label",
                    "used_percent",
                    "free_gb",
                    "total_gb",
                    "drive_type",
                },
                set(disk.keys()),
            )
            self.assertRegex(disk["drive"], r"^[A-Z]:\\$")

    def test_physical_disk_topology_filters_to_four_real_disks_and_merges_c_e(self):
        tib = 1024**4
        gib = 1024**3
        raw = [
            {
                "device_id": "0",
                "model": "Hitachi HUS724040ALE641",
                "bus_type": "SATA",
                "media_type": "HDD",
                "capacity_bytes": 4 * tib,
                "volumes": [
                    {"drive": "D:\\", "label": "Data", "capacity_bytes": 4 * tib, "free_bytes": 800 * gib, "drive_type": 3}
                ],
            },
            {
                "device_id": "1",
                "model": "Predator SSD GM7000 4TB",
                "bus_type": "NVMe",
                "media_type": "SSD",
                "capacity_bytes": 4 * tib,
                "volumes": [
                    {"drive": "C:\\", "label": "Windows", "capacity_bytes": 1 * tib, "free_bytes": 100 * gib, "drive_type": 3},
                    {"drive": "E:\\", "label": "Projects", "capacity_bytes": 3 * tib, "free_bytes": 300 * gib, "drive_type": 3},
                ],
            },
            {
                "device_id": "2",
                "model": "XPG GAMMIX S50 Lite",
                "bus_type": "NVMe",
                "media_type": "SSD",
                "capacity_bytes": 2 * tib,
                "volumes": [
                    {"drive": "G:\\", "label": "Backup", "capacity_bytes": 2 * tib, "free_bytes": 1 * tib, "drive_type": 3}
                ],
            },
            {
                "device_id": "3",
                "model": "Romex RAMDISK",
                "bus_type": "RAM",
                "media_type": "RAM Disk",
                "capacity_bytes": 12 * gib,
                "volumes": [
                    {"drive": "Z:\\", "label": "Cache", "capacity_bytes": 12 * gib, "free_bytes": 4 * gib, "drive_type": 6}
                ],
            },
            {
                "device_id": "4",
                "model": "Microsoft Virtual Disk",
                "bus_type": "File Backed Virtual",
                "media_type": "Unspecified",
                "capacity_bytes": 300 * gib,
                "volumes": [
                    {"drive": "V:\\", "label": "DevDrive", "capacity_bytes": 300 * gib, "free_bytes": 100 * gib, "drive_type": 3}
                ],
            },
            {
                "device_id": "5",
                "model": "Lenovo thinkplus 1TB",
                "bus_type": "USB",
                "media_type": "SSD",
                "capacity_bytes": 1 * tib,
                "pnp_device_id": "USBSTOR\\DISK&VEN_LENOVO",
                "volumes": [
                    {"drive": "H:\\", "label": "Cold", "capacity_bytes": 1 * tib, "free_bytes": 700 * gib, "drive_type": 3}
                ],
            },
            {
                "device_id": "6",
                "model": "Kingston DataTraveler",
                "bus_type": "USB",
                "media_type": "Removable",
                "capacity_bytes": 28_800_000_000,
                "pnp_device_id": "USBSTOR\\DISK&VEN_KINGSTON",
                "volumes": [
                    {"drive": "F:\\", "label": "recover", "capacity_bytes": 28_800_000_000, "free_bytes": 10 * gib, "drive_type": 2}
                ],
            },
        ]

        disks = metrics_agent._filter_physical_disk_topology(raw)

        self.assertEqual(["0", "1", "2", "5"], [disk["device_id"] for disk in disks])
        predator = next(disk for disk in disks if disk["device_id"] == "1")
        self.assertEqual(["C:\\", "E:\\"], predator["volume_drives"])

    def test_small_usb_filter_uses_strict_32_billion_byte_boundary(self):
        raw = [
            {
                "device_id": "6",
                "model": "Small USB",
                "bus_type": "USB",
                "media_type": "Removable",
                "capacity_bytes": 31_999_999_999,
                "volumes": [],
            },
            {
                "device_id": "7",
                "model": "Boundary USB",
                "bus_type": "USB",
                "media_type": "Removable",
                "capacity_bytes": 32_000_000_000,
                "volumes": [],
            },
        ]

        disks = metrics_agent._filter_physical_disk_topology(raw)

        self.assertEqual(["7"], [disk["device_id"] for disk in disks])

    def test_physical_disk_rate_sampler_reports_differential_rates(self):
        readings = iter(
            [
                {
                    "PhysicalDrive1": SimpleNamespace(
                        read_bytes=1_000,
                        write_bytes=2_000,
                        read_time=100,
                        write_time=200,
                    )
                },
                {
                    "PhysicalDrive1": SimpleNamespace(
                        read_bytes=2_024,
                        write_bytes=3_024,
                        read_time=200,
                        write_time=250,
                    )
                },
            ]
        )
        timestamps = iter([10.0, 10.5])
        sampler = metrics_agent.PhysicalDiskRateSampler(
            read_counters=lambda: next(readings),
            now=lambda: next(timestamps),
        )
        topology = [{"device_id": "1"}]

        first = sampler.sample(topology)["1"]
        second = sampler.sample(topology)["1"]

        self.assertIsNone(first["read_bytes_per_second"])
        self.assertIsNone(first["write_bytes_per_second"])
        self.assertEqual("warming", first["status"])
        self.assertEqual(2048.0, second["read_bytes_per_second"])
        self.assertEqual(2048.0, second["write_bytes_per_second"])
        self.assertEqual(30.0, second["activity_percent"])
        self.assertEqual("active", second["status"])

    def test_read_physical_disks_combines_topology_rates_and_lhm_temperature(self):
        topology = [
            {
                "device_id": "1",
                "model": "Predator SSD GM7000 4TB",
                "bus_type": "NVMe",
                "media_type": "SSD",
                "volume_drives": ["C:\\", "E:\\"],
                "capacity_gb": 3815.0,
                "used_percent": 90.6,
                "free_gb": 358.0,
            }
        ]
        rates = {
            "1": {
                "read_bytes_per_second": 2_048.0,
                "write_bytes_per_second": 4_096.0,
                "activity_percent": 3.0,
                "source": "psutil",
                "status": "active",
            }
        }
        lhm = {
            "disk_sensors": [
                {
                    "model": "Predator SSD GM7000 4TB",
                    "temperature_celsius": 58.0,
                    "activity_percent": 4.5,
                    "total_space_gb": 4096.8,
                }
            ],
            "source": "lhm",
            "status": "live",
        }

        with (
            patch.object(metrics_agent, "read_physical_disk_topology", return_value=topology),
            patch.object(metrics_agent._PHYSICAL_DISK_RATE_SAMPLER, "sample", return_value=rates),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value=lhm),
        ):
            disks = metrics_agent.read_physical_disks()

        self.assertEqual(1, len(disks))
        self.assertEqual(
            {
                "device_id",
                "model",
                "bus_type",
                "media_type",
                "volume_drives",
                "capacity_gb",
                "used_percent",
                "free_gb",
                "read_bytes_per_second",
                "write_bytes_per_second",
                "activity_percent",
                "temperature_celsius",
                "stale_fields",
                "source",
                "status",
            },
            set(disks[0]),
        )
        self.assertEqual([], disks[0]["stale_fields"])
        self.assertEqual(58.0, disks[0]["temperature_celsius"])
        self.assertEqual(4.5, disks[0]["activity_percent"])
        self.assertEqual("win32_cim+psutil+lhm", disks[0]["source"])

    def test_physical_disks_are_sorted_for_system_nvme_hdd_usb_display(self):
        disks = [
            {"device_id": "0", "volume_drives": ["D:\\"], "bus_type": "SATA", "media_type": "HDD"},
            {"device_id": "1", "volume_drives": ["C:\\", "E:\\"], "bus_type": "NVMe", "media_type": "SSD"},
            {"device_id": "2", "volume_drives": ["G:\\"], "bus_type": "NVMe", "media_type": "SSD"},
            {"device_id": "5", "volume_drives": ["H:\\"], "bus_type": "USB", "media_type": "SSD"},
        ]

        ordered = sorted(disks, key=metrics_agent._physical_disk_display_sort_key)

        self.assertEqual(["1", "2", "0", "5"], [disk["device_id"] for disk in ordered])

    def test_physical_topology_cold_refresh_is_non_blocking(self):
        release = threading.Event()

        def slow_read():
            release.wait(timeout=1.0)
            return []

        with patch.object(metrics_agent, "_read_physical_disk_topology_windows", side_effect=slow_read):
            started = time.perf_counter()
            disks = metrics_agent.read_physical_disk_topology()
            elapsed = time.perf_counter() - started
            release.set()

        self.assertEqual([], disks)
        self.assertLess(elapsed, 0.1)

    def test_snapshot_handler_returns_json(self):
        expected = metrics_agent.empty_snapshot()
        expected["time"] = "2026-07-04T00:00:00Z"
        expected["disks"] = [
            {
                "drive": "C:\\",
                "label": "Windows",
                "used_percent": 50.0,
                "free_gb": 10.0,
                "total_gb": 20.0,
                "drive_type": "fixed",
            }
        ]

        responses = iter((expected, RuntimeError("synthetic provider failure"), expected))
        def provider():
            result = next(responses)
            if isinstance(result, Exception):
                raise result
            return result
        server = metrics_agent.create_server(
            "127.0.0.1",
            0,
            snapshot_provider=provider,
        )
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        try:
            host, port = server.server_address
            with urllib.request.urlopen(
                f"http://{host}:{port}/snapshot",
                timeout=2,
            ) as response:
                body = response.read()

            payload = json.loads(body.decode("utf-8"))
            self.assertEqual(200, response.status)
            self.assertEqual("application/json", response.headers["Content-Type"])
            self.assertEqual(expected, payload)
            for failed in (True, False):
                with urllib.request.urlopen(f"http://{host}:{port}/snapshot", timeout=2) as response:
                    payload = json.loads(response.read().decode("utf-8"))
                    self.assertEqual(200, response.status)
                if failed:
                    self.assertEqual(REQUIRED_SNAPSHOT_KEYS, set(payload))
                    self.assertEqual({"level": "warn", "message": "数据暂不可用", "items": []}, payload["alert"])
                    self.assertEqual("degraded", payload["health"]["status"])
                    self.assertEqual([{"component": "snapshot", "error": "RuntimeError: synthetic provider failure"}], payload["health"]["errors"])
                else:
                    self.assertEqual(expected, payload)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)

    def test_metrics_server_rejects_non_loopback_and_dns_listen_hosts(self):
        for host in ("0.0.0.0", "192.0.2.1", "localhost"):
            with self.subTest(host=host), self.assertRaises(ValueError):
                metrics_agent.create_server(host, 0)

    def test_local_addresses_does_not_depend_on_dns_lookup(self):
        with patch.object(
            metrics_agent.socket,
            "getaddrinfo",
            side_effect=AssertionError("DNS lookup should not be used"),
        ):
            addresses = metrics_agent._local_addresses()

        self.assertIsInstance(addresses, list)

    def test_weather_snapshot_parses_weather_shim_payload(self):
        payload = {
            "code": "200",
            "updateTime": "2026-07-05T08:20:00+08:00",
            "now": {
                "temp": "31",
                "text": "晴",
                "humidity": "38",
                "aqi": "75",
                "windDir": "北",
                "windScale": "2",
            },
            "daily": {
                "temperature_max": 34.2,
                "temperature_min": 25.8,
                "precipitation_probability_max": 45,
            },
        }

        weather = metrics_agent._weather_from_qweather_payload("Test City", payload)

        self.assertEqual("Test City", weather["city"])
        self.assertEqual(31.0, weather["temperature_celsius"])
        self.assertEqual("31°C", weather["temperature_text"])
        self.assertEqual("晴", weather["condition"])
        self.assertEqual(75, weather["aqi"])
        self.assertEqual(38.0, weather["humidity_percent"])
        self.assertEqual("北 2级", weather["wind_text"])
        self.assertEqual(34.2, weather["high_temperature_celsius"])
        self.assertEqual(25.8, weather["low_temperature_celsius"])
        self.assertEqual(45.0, weather["rain_probability_percent"])
        self.assertEqual("weather_shim", weather["source"])

    def test_weather_request_has_no_built_in_location(self):
        city, location = metrics_agent._configured_weather_request({}, {})

        self.assertIsNone(city)
        self.assertEqual("configured", location)

    def test_weather_request_accepts_external_location(self):
        city, location = metrics_agent._configured_weather_request(
            {},
            {
                "TURZX_WEATHER_CITY": "Test City",
                "TURZX_WEATHER_LOCATION": "test-location",
            },
        )

        self.assertEqual("Test City", city)
        self.assertEqual("test-location", location)

    def test_weather_cold_refresh_is_non_blocking_when_shim_is_slow(self):
        entered = threading.Event()
        release = threading.Event()

        def slow_fetch(url, timeout):
            entered.set()
            release.wait(timeout=1.0)
            return {
                "code": "200",
                "now": {"temp": "31", "text": "晴"},
            }

        with (
            patch.object(
                metrics_agent,
                "_load_config",
                return_value={"weather": {"city": "Test City"}},
            ),
            patch.object(metrics_agent, "_fetch_json", side_effect=slow_fetch),
        ):
            started = time.perf_counter()
            weather = metrics_agent.read_weather_snapshot()
            elapsed = time.perf_counter() - started
            self.assertTrue(entered.wait(timeout=0.2))
            release.set()
            deadline = time.monotonic() + 1.0
            while metrics_agent._weather_refreshing and time.monotonic() < deadline:
                time.sleep(0.01)

        self.assertEqual("fallback", weather["source"])
        self.assertEqual("connecting", weather["status"])
        self.assertLess(elapsed, 0.1)

    def test_build_snapshot_does_not_wait_for_slow_weather(self):
        entered = threading.Event()
        release = threading.Event()

        def slow_fetch(url, timeout):
            entered.set()
            release.wait(timeout=1.0)
            return {
                "code": "200",
                "now": {"temp": "31", "text": "晴"},
            }

        with (
            patch.object(
                metrics_agent,
                "_load_config",
                return_value={"weather": {"city": "Test City"}},
            ),
            patch.object(metrics_agent, "_fetch_json", side_effect=slow_fetch),
            patch.object(metrics_agent, "read_foreground_app", return_value=metrics_agent.empty_snapshot()["foreground_app"]),
            patch.object(metrics_agent, "read_cpu_snapshot", return_value=metrics_agent.empty_snapshot()["cpu"]),
            patch.object(metrics_agent, "read_gpu_snapshot", return_value=metrics_agent.empty_snapshot()["gpu"]),
            patch.object(metrics_agent, "read_fps_snapshot", return_value=metrics_agent.empty_snapshot()["fps"]),
            patch.object(metrics_agent, "read_memory_snapshot", return_value=metrics_agent.empty_snapshot()["memory"]),
            patch.object(metrics_agent, "enumerate_disks", return_value=[]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "read_network_snapshot", return_value=metrics_agent.empty_snapshot()["network"]),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value={}),
            patch.object(metrics_agent, "_maybe_write_data_trust_log"),
        ):
            started = time.perf_counter()
            metrics_agent.build_snapshot()
            elapsed = time.perf_counter() - started
            self.assertTrue(entered.wait(timeout=0.2))
            release.set()
            deadline = time.monotonic() + 1.0
            while metrics_agent._weather_refreshing and time.monotonic() < deadline:
                time.sleep(0.01)

        self.assertLess(elapsed, 0.2)

    def test_parse_float_accepts_libre_hardware_monitor_degree_text(self):
        self.assertEqual(66.4, metrics_agent._parse_float("66.4 ｡紊"))
        self.assertEqual(1.308, metrics_agent._parse_float("1.308 V"))

    def test_lhm_sensor_snapshot_extracts_cpu_and_gpu_physical_metrics(self):
        payload = {
            "Text": "Sensor",
            "Children": [
                {
                    "Text": "WLY",
                    "Children": [
                        {
                            "Text": "AMD Ryzen 9 9950X3D",
                            "Children": [
                                {
                                    "Text": "Clocks",
                                    "Children": [
                                        {"Text": "Cores (Average)", "Value": "5557.0 MHz"},
                                        {"Text": "Cores (Average Effective)", "Value": "1734.0 MHz"},
                                    ],
                                },
                                {"Text": "Powers", "Children": [{"Text": "Package", "Value": "144.8 W"}]},
                                {"Text": "Temperatures", "Children": [{"Text": "Core (Tctl/Tdie)", "Value": "66.4 ｡紊"}]},
                            ],
                        },
                        {
                            "Text": "Gigabyte X870E AORUS PRO ICE",
                            "Children": [
                                {"Text": "Voltages", "Children": [{"Text": "Vcore", "Value": "1.308 V"}]},
                                {
                                    "Text": "ITE IT8696E",
                                    "Children": [
                                        {
                                            "Text": "Temperatures",
                                            "Children": [{"Text": "System #1", "Value": "35.0 °C"}],
                                        }
                                    ],
                                },
                            ],
                        },
                        {
                            "Text": "Asgard - VAM5UH64C32BG-DVALWA (#1)",
                            "Children": [
                                {
                                    "Text": "Temperatures",
                                    "Children": [{"Text": "DIMM #1", "Value": "61.3 °C"}],
                                }
                            ],
                        },
                        {
                            "Text": "Asgard - VAM5UH64C32BG-DVALWA (#3)",
                            "Children": [
                                {
                                    "Text": "Temperatures",
                                    "Children": [{"Text": "DIMM #3", "Value": "62.0 °C"}],
                                }
                            ],
                        },
                        {
                            "Text": "NVIDIA GeForce RTX 5090 D",
                            "Children": [
                                {"Text": "Voltages", "Children": [{"Text": "GPU Core Voltage", "Value": "0.985 V"}]},
                                {"Text": "Powers", "Children": [{"Text": "GPU Package", "Value": "154.4 W"}]},
                                {
                                    "Text": "Clocks",
                                    "Children": [
                                        {"Text": "GPU Core", "Value": "2835.0 MHz"},
                                        {"Text": "GPU Memory", "Value": "16401.0 MHz"},
                                    ],
                                },
                                {
                                    "Text": "Temperatures",
                                    "Children": [
                                        {"Text": "GPU Core", "Value": "54.0 °C"},
                                        {"Text": "GPU Memory Junction", "Value": "70.0 °C"},
                                    ],
                                },
                            ],
                        },
                        {
                            "Text": "XPG GAMMIX S50 Lite",
                            "Children": [
                                {
                                    "Text": "Temperatures",
                                    "Children": [
                                        {"Text": "Composite Temperature", "Value": "49.0 °C"},
                                        {"Text": "Temperature #1", "Value": "-217.0 °C"},
                                    ],
                                },
                                {
                                    "Text": "Load",
                                    "Children": [
                                        {"Text": "Used Space", "Value": "40.2 %"},
                                        {"Text": "Total Activity", "Value": "46.2 %"},
                                    ],
                                },
                                {
                                    "Text": "Data",
                                    "Children": [{"Text": "Total Space", "Value": "2048.4 GB"}],
                                },
                            ],
                        },
                    ],
                }
            ],
        }

        sensors = metrics_agent._lhm_sensor_snapshot_from_payload(payload)

        self.assertEqual(66.4, sensors["cpu_temperature_celsius"])
        self.assertEqual(144.8, sensors["cpu_power_watts"])
        self.assertEqual(1.308, sensors["cpu_core_voltage"])
        self.assertEqual(5557.0, sensors["cpu_clock_mhz"])
        self.assertEqual(0.985, sensors["gpu_core_voltage"])
        self.assertEqual(154.4, sensors["gpu_power_watts"])
        self.assertEqual(54.0, sensors["gpu_temperature_celsius"])
        self.assertEqual(2835.0, sensors["gpu_core_clock_mhz"])
        self.assertEqual(16401.0, sensors["gpu_memory_clock_mhz"])
        self.assertEqual(70.0, sensors["gpu_hotspot_temperature_celsius"])
        self.assertEqual(35.0, sensors["motherboard_temperature_celsius"])
        self.assertEqual([61.3, 62.0], sensors["module_temperatures_celsius"])
        self.assertEqual(49.0, sensors["disk_sensors"][0]["temperature_celsius"])
        self.assertEqual(46.2, sensors["disk_sensors"][0]["activity_percent"])

    def test_lhm_url_candidates_use_config_and_cache_last_successful_endpoint(self):
        attempts = []

        def fake_fetch(url, timeout):
            attempts.append(url)
            if url == "http://127.0.0.1:18085/data.json":
                return {"Text": "Sensor", "Children": []}
            raise OSError("not listening")

        with (
            patch.dict(
                metrics_agent.os.environ,
                {"TURZX_LHM_SENSOR_URL": "http://127.0.0.1:18084"},
                clear=False,
            ),
            patch.object(
                metrics_agent,
                "_load_config",
                return_value={"metrics": {"lhmUrls": ["http://127.0.0.1:18085"]}},
            ),
            patch.object(metrics_agent, "_fetch_json", side_effect=fake_fetch),
        ):
            first_payload, first_url = metrics_agent._fetch_lhm_sensor_payload()
            attempts.clear()
            second_payload, second_url = metrics_agent._fetch_lhm_sensor_payload()

        self.assertEqual({"Text": "Sensor", "Children": []}, first_payload)
        self.assertEqual("http://127.0.0.1:18085/data.json", first_url)
        self.assertEqual(first_payload, second_payload)
        self.assertEqual(first_url, second_url)
        self.assertEqual(["http://127.0.0.1:18085/data.json"], attempts)

    def test_lhm_average_clock_is_reported_without_effective_clock(self):
        payload = {
            "Text": "Sensor",
            "Children": [
                {
                    "Text": "CPU",
                    "Children": [
                        {
                            "Text": "Clocks",
                            "Children": [
                                {"Text": "Cores (Average)", "Value": "5557.0 MHz"},
                            ],
                        }
                    ],
                }
            ],
        }

        sensors = metrics_agent._lhm_sensor_snapshot_from_payload(payload)

        self.assertEqual(5557.0, sensors["cpu_clock_mhz"])

    def test_lhm_effective_clock_without_average_is_not_reported(self):
        payload = {
            "Text": "Sensor",
            "Children": [
                {
                    "Text": "CPU",
                    "Children": [
                        {
                            "Text": "Clocks",
                            "Children": [
                                {"Text": "Cores (Average Effective)", "Value": "1734.0 MHz"},
                            ],
                        }
                    ],
                }
            ],
        }

        sensors = metrics_agent._lhm_sensor_snapshot_from_payload(payload)

        self.assertIsNone(sensors["cpu_clock_mhz"])

    def test_lhm_average_clock_wins_regardless_of_sensor_order(self):
        for clocks in (
            [
                {"Text": "Cores (Average)", "Value": "5557.0 MHz"},
                {"Text": "Cores (Average Effective)", "Value": "1734.0 MHz"},
            ],
            [
                {"Text": "Cores (Average Effective)", "Value": "1734.0 MHz"},
                {"Text": "Cores (Average)", "Value": "5557.0 MHz"},
            ],
        ):
            with self.subTest(clocks=clocks):
                payload = {
                    "Text": "Sensor",
                    "Children": [
                        {
                            "Text": "CPU",
                            "Children": [{"Text": "Clocks", "Children": clocks}],
                        }
                    ],
                }

                sensors = metrics_agent._lhm_sensor_snapshot_from_payload(payload)

                self.assertEqual(5557.0, sensors["cpu_clock_mhz"])

    def test_lhm_zero_average_clock_is_not_reported(self):
        payload = {
            "Text": "Sensor",
            "Children": [
                {
                    "Text": "CPU",
                    "Children": [
                        {
                            "Text": "Clocks",
                            "Children": [
                                {"Text": "Cores (Average)", "Value": "0.0 MHz"},
                            ],
                        }
                    ],
                }
            ],
        }

        sensors = metrics_agent._lhm_sensor_snapshot_from_payload(payload)

        self.assertIsNone(sensors["cpu_clock_mhz"])

    def test_build_snapshot_merges_lhm_metrics_and_refresh_interval(self):
        fake_cpu = metrics_agent.empty_snapshot()["cpu"]
        fake_cpu["clock_mhz"] = 4292.0
        fake_cpu["clock_ghz"] = 4.29
        fake_cpu["source"] = "win32_getsystemtimes+psutil"
        fake_gpu = metrics_agent._fallback_gpu_snapshot()
        fake_memory = metrics_agent.empty_snapshot()["memory"]
        lhm = {
            "cpu_temperature_celsius": 66.4,
            "cpu_power_watts": 144.8,
            "cpu_core_voltage": 1.308,
            "cpu_clock_mhz": 1734.0,
            "gpu_core_voltage": 0.985,
            "gpu_temperature_celsius": 54.0,
            "gpu_power_watts": 154.4,
            "gpu_core_clock_mhz": 2835.0,
            "gpu_memory_clock_mhz": 16401.0,
            "motherboard_temperature_celsius": 35.0,
            "module_temperatures_celsius": [61.3, 62.0],
            "source": "lhm",
            "status": "live",
        }

        with (
            patch.object(metrics_agent, "read_weather_snapshot", return_value=metrics_agent.empty_snapshot()["weather"]),
            patch.object(metrics_agent, "enumerate_disks", return_value=[]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(metrics_agent, "read_network_snapshot", return_value=metrics_agent.empty_snapshot()["network"]),
            patch.object(metrics_agent, "read_foreground_app", return_value=metrics_agent.empty_snapshot()["foreground_app"]),
            patch.object(metrics_agent, "read_cpu_snapshot", return_value=fake_cpu),
            patch.object(metrics_agent, "read_gpu_snapshot", return_value=fake_gpu),
            patch.object(metrics_agent, "read_memory_snapshot", return_value=fake_memory),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value=lhm),
            patch.object(metrics_agent, "_configured_refresh_interval_seconds", return_value=1.0),
            patch.object(metrics_agent, "_DPC_TIME_SAMPLER", SimpleNamespace(sample=lambda: 0.2)),
        ):
            snapshot = metrics_agent.build_snapshot()

        self.assertEqual(66.4, snapshot["cpu"]["temperature_celsius"])
        self.assertEqual(144.8, snapshot["cpu"]["power_watts"])
        self.assertEqual(1.308, snapshot["cpu"]["core_voltage"])
        self.assertEqual(1734.0, snapshot["cpu"]["clock_mhz"])
        self.assertEqual(1.734, snapshot["cpu"]["clock_ghz"])
        self.assertEqual("win32_getsystemtimes+psutil+lhm", snapshot["cpu"]["source"])
        self.assertEqual(0.985, snapshot["gpu"]["core_voltage"])
        self.assertEqual(54.0, snapshot["gpu"]["temperature_celsius"])
        self.assertEqual(154.4, snapshot["gpu"]["power_watts"])
        self.assertEqual(2835.0, snapshot["gpu"]["core_clock_mhz"])
        self.assertEqual(16401.0, snapshot["gpu"]["memory_clock_mhz"])
        self.assertEqual(35.0, snapshot["memory"]["motherboard_temperature_celsius"])
        self.assertEqual([61.3, 62.0], snapshot["memory"]["module_temperatures_celsius"])
        self.assertEqual(1.0, snapshot["health"]["refresh_interval_seconds"])
        self.assertIsNone(snapshot["health"]["dpc_latency_us"])
        self.assertEqual(0.2, snapshot["network"]["dpc_percent"])
        self.assertIn("pdh", snapshot["network"]["source"])

    def test_windows_dpc_sampler_reports_real_percent_contract(self):
        sampler = metrics_agent.WindowsDpcTimeSampler(read_value=lambda: 0.23456)

        self.assertEqual(0.235, sampler.sample())

    def test_windows_dpc_sampler_failure_is_nonfatal(self):
        sampler = metrics_agent.WindowsDpcTimeSampler(
            read_value=lambda: (_ for _ in ()).throw(OSError("counter unavailable"))
        )

        self.assertIsNone(sampler.sample())

    def test_build_snapshot_surfaces_fps_error_in_health_and_header(self):
        fps_error = metrics_agent.empty_snapshot()["fps"]
        fps_error.update(
            {
                "status": "error",
                "source": "timeaudit_postgres",
                "detail": "TimeoutError",
            }
        )
        with (
            patch.object(metrics_agent, "read_weather_snapshot", return_value=metrics_agent.empty_snapshot()["weather"]),
            patch.object(metrics_agent, "read_foreground_app", return_value=metrics_agent.empty_snapshot()["foreground_app"]),
            patch.object(metrics_agent, "read_cpu_snapshot", return_value=metrics_agent.empty_snapshot()["cpu"]),
            patch.object(metrics_agent, "read_gpu_snapshot", return_value=metrics_agent.empty_snapshot()["gpu"]),
            patch.object(metrics_agent, "read_fps_snapshot", return_value=fps_error),
            patch.object(metrics_agent, "read_memory_snapshot", return_value=metrics_agent.empty_snapshot()["memory"]),
            patch.object(metrics_agent, "enumerate_disks", return_value=[]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "read_network_snapshot", return_value=metrics_agent.empty_snapshot()["network"]),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value={}),
            patch.object(metrics_agent, "_DPC_TIME_SAMPLER", SimpleNamespace(sample=lambda: None)),
            patch.object(metrics_agent, "_maybe_write_data_trust_log"),
        ):
            snapshot = metrics_agent.build_snapshot()

        self.assertEqual("degraded", snapshot["health"]["status"])
        self.assertEqual("warn", snapshot["alert"]["level"])
        self.assertEqual("采集异常 1 项", snapshot["alert"]["message"])

    def test_lhm_sensor_snapshot_returns_stale_cache_while_background_refresh_runs(self):
        if hasattr(metrics_agent, "_reset_lhm_cache_for_tests"):
            metrics_agent._reset_lhm_cache_for_tests()
        cached = {"cpu_clock_mhz": 1734.0, "source": "lhm", "status": "live"}
        metrics_agent._lhm_cache_value = cached
        metrics_agent._lhm_cache_expires_at = 0.0
        metrics_agent._lhm_last_success_at = time.monotonic()
        refresh_calls = []

        with (
            patch.object(
                metrics_agent,
                "_fetch_json",
                side_effect=AssertionError("sync LHM fetch should not run"),
            ),
            patch.object(
                metrics_agent,
                "_start_lhm_sensor_refresh_locked",
                side_effect=lambda: refresh_calls.append(True),
            ),
        ):
            sensors = metrics_agent.read_lhm_sensor_snapshot()

        self.assertEqual(1734.0, sensors["cpu_clock_mhz"])
        self.assertEqual("lhm_stale", sensors["source"])
        self.assertEqual("stale", sensors["status"])
        self.assertEqual([True], refresh_calls)

    def test_lhm_sensor_snapshot_cold_cache_returns_connecting_without_blocking(self):
        if hasattr(metrics_agent, "_reset_lhm_cache_for_tests"):
            metrics_agent._reset_lhm_cache_for_tests()
        refresh_calls = []

        with (
            patch.object(
                metrics_agent,
                "_fetch_json",
                side_effect=AssertionError("sync LHM fetch should not run"),
            ),
            patch.object(
                metrics_agent,
                "_start_lhm_sensor_refresh_locked",
                side_effect=lambda: refresh_calls.append(True),
            ),
        ):
            sensors = metrics_agent.read_lhm_sensor_snapshot()

        self.assertEqual("lhm", sensors["source"])
        self.assertEqual("connecting", sensors["status"])
        self.assertEqual([True], refresh_calls)

    def test_lhm_sensor_snapshot_drops_values_after_stale_window(self):
        metrics_agent._lhm_cache_value = {
            "cpu_clock_mhz": 1734.0,
            "source": "lhm",
            "status": "live",
        }
        metrics_agent._lhm_cache_expires_at = 0.0
        metrics_agent._lhm_last_success_at = (
            time.monotonic() - metrics_agent.LHM_LAST_GOOD_MAX_AGE_SECONDS - 1.0
        )

        with patch.object(metrics_agent, "_start_lhm_sensor_refresh_locked"):
            sensors = metrics_agent.read_lhm_sensor_snapshot()

        self.assertNotIn("cpu_clock_mhz", sensors)
        self.assertEqual("lhm", sensors["source"])
        self.assertEqual("unavailable", sensors["status"])

    def test_lhm_refresh_failure_marks_recent_cache_stale(self):
        metrics_agent._lhm_cache_value = {
            "cpu_clock_mhz": 1734.0,
            "source": "lhm",
            "status": "live",
        }
        metrics_agent._lhm_last_success_at = time.monotonic()
        metrics_agent._lhm_refreshing = True

        with patch.object(
            metrics_agent,
            "_fetch_lhm_sensor_payload",
            side_effect=OSError("endpoint down"),
        ):
            metrics_agent._refresh_lhm_sensor_cache()
        sensors = metrics_agent.read_lhm_sensor_snapshot()

        self.assertEqual(1734.0, sensors["cpu_clock_mhz"])
        self.assertEqual("lhm_stale", sensors["source"])
        self.assertEqual("stale", sensors["status"])

    def test_network_rate_sampler_reports_bytes_per_second_from_delta(self):
        readings = iter(
            [
                SimpleNamespace(bytes_recv=1_000, bytes_sent=2_000),
                SimpleNamespace(bytes_recv=2_024, bytes_sent=3_024),
            ]
        )
        timestamps = iter([10.0, 10.5])
        sampler = metrics_agent.NetworkRateSampler(
            read_counters=lambda: next(readings),
            now=lambda: next(timestamps),
        )

        first = sampler.sample()
        second = sampler.sample()

        self.assertIsNone(first["rx_bytes_per_sec"])
        self.assertIsNone(first["tx_bytes_per_sec"])
        self.assertEqual(2048.0, second["rx_bytes_per_sec"])
        self.assertEqual(2048.0, second["tx_bytes_per_sec"])

    def test_public_network_counter_reader_uses_only_configured_physical_interface(self):
        class FakePsutil:
            def __init__(self):
                self.calls = []

            def net_io_counters(self, pernic=False, nowrap=True):
                self.calls.append((pernic, nowrap))
                if not pernic:
                    raise AssertionError("aggregate counters must never be used")
                return {
                    "Synthetic Ethernet": SimpleNamespace(bytes_recv=10_000, bytes_sent=2_000),
                    "Synthetic Tunnel": SimpleNamespace(bytes_recv=9_000, bytes_sent=8_000),
                }

        fake = FakePsutil()
        with (
            patch.object(metrics_agent, "_optional_import", return_value=fake),
            patch.object(
                metrics_agent,
                "_configured_public_network_interface",
                return_value="Synthetic Ethernet",
            ),
        ):
            reading = metrics_agent._read_network_counters_psutil()

        self.assertEqual([(True, False)], fake.calls)
        self.assertEqual(10_000, reading["bytes_recv"])
        self.assertEqual(2_000, reading["bytes_sent"])
        self.assertEqual("Synthetic Ethernet", reading["interface_name"])
        self.assertEqual("psutil_public_egress", reading["source"])

    def test_public_network_counter_reader_fails_closed_when_interface_is_missing(self):
        fake = SimpleNamespace(
            net_io_counters=lambda pernic=False, nowrap=True: {
                "Synthetic Tunnel": SimpleNamespace(bytes_recv=9_000, bytes_sent=8_000)
            }
        )
        with (
            patch.object(metrics_agent, "_optional_import", return_value=fake),
            patch.object(
                metrics_agent,
                "_configured_public_network_interface",
                return_value="Synthetic Ethernet",
            ),
        ):
            reading = metrics_agent._read_network_counters_psutil()

        self.assertIsNone(reading)

    def test_network_rate_sampler_resets_baseline_when_public_interface_changes(self):
        readings = iter(
            [
                {"bytes_recv": 1_000, "bytes_sent": 2_000, "interface_name": "Ethernet", "source": "psutil_public_egress"},
                {"bytes_recv": 2_000, "bytes_sent": 3_000, "interface_name": "Ethernet", "source": "psutil_public_egress"},
                {"bytes_recv": 50, "bytes_sent": 80, "interface_name": "Wi-Fi", "source": "psutil_public_egress"},
            ]
        )
        timestamps = iter([10.0, 11.0, 12.0])
        sampler = metrics_agent.NetworkRateSampler(
            read_counters=lambda: next(readings),
            now=lambda: next(timestamps),
        )

        sampler.sample()
        second = sampler.sample()
        changed = sampler.sample()

        self.assertEqual(1_000.0, second["rx_bytes_per_sec"])
        self.assertIsNone(changed["rx_bytes_per_sec"])
        self.assertIsNone(changed["tx_bytes_per_sec"])
        self.assertEqual("Wi-Fi", changed["interface_name"])

    def test_network_rate_sampler_discards_baseline_across_missing_interface(self):
        readings = iter(
            [
                {"bytes_recv": 1_000, "bytes_sent": 2_000, "interface_name": "Ethernet", "source": "psutil_public_egress"},
                None,
                {"bytes_recv": 9_000, "bytes_sent": 5_000, "interface_name": "Ethernet", "source": "psutil_public_egress"},
                {"bytes_recv": 10_000, "bytes_sent": 5_500, "interface_name": "Ethernet", "source": "psutil_public_egress"},
            ]
        )
        timestamps = iter([10.0, 11.0, 20.0, 21.0])
        sampler = metrics_agent.NetworkRateSampler(
            read_counters=lambda: next(readings),
            now=lambda: next(timestamps),
        )

        sampler.sample()
        missing = sampler.sample()
        recovered_baseline = sampler.sample()
        recovered_rate = sampler.sample()

        self.assertIsNone(missing["rx_bytes_per_sec"])
        self.assertIsNone(recovered_baseline["rx_bytes_per_sec"])
        self.assertEqual(1_000.0, recovered_rate["rx_bytes_per_sec"])
        self.assertEqual(500.0, recovered_rate["tx_bytes_per_sec"])

    def test_public_egress_selector_rejects_virtual_and_ambiguous_candidates(self):
        candidates = [
            {
                "interface_alias": "Synthetic Tunnel",
                "hardware_interface": False,
                "virtual": True,
                "status": "Up",
                "ipv4_gateway": "198.18.0.2",
                "route_metric": 0,
                "interface_metric": 0,
            },
            {
                "interface_alias": "Synthetic Ethernet",
                "hardware_interface": True,
                "virtual": False,
                "status": "Up",
                "ipv4_gateway": "192.0.2.1",
                "route_metric": 5,
                "interface_metric": 20,
            },
        ]
        self.assertEqual(
            "Synthetic Ethernet",
            metrics_agent._select_public_egress_interface(candidates),
        )

        ambiguous = [dict(candidates[1]), dict(candidates[1])]
        ambiguous[1]["interface_alias"] = "Synthetic Wi-Fi"
        self.assertIsNone(metrics_agent._select_public_egress_interface(ambiguous))

    def test_network_latency_sampler_reports_ping_jitter_and_loss(self):
        readings = iter([55.0, 61.0, None])
        sampler = metrics_agent.NetworkLatencySampler(
            read_ping_ms=lambda: next(readings),
            now=lambda: 10.0,
            ttl_seconds=30.0,
        )

        sampler._refresh()
        first = sampler.sample()
        sampler._refresh()
        second = sampler.sample()
        sampler._refresh()
        third = sampler.sample()

        self.assertEqual(55.0, first["ping_ms"])
        self.assertEqual(0.0, first["jitter_ms"])
        self.assertEqual(0.0, first["packet_loss_percent"])
        self.assertEqual(61.0, second["ping_ms"])
        self.assertEqual(6.0, second["jitter_ms"])
        self.assertEqual(33.3, third["packet_loss_percent"])

    def test_network_latency_cold_refresh_is_non_blocking(self):
        release = threading.Event()

        def slow_ping():
            release.wait(timeout=1.0)
            return 55.0

        sampler = metrics_agent.NetworkLatencySampler(
            read_ping_ms=slow_ping,
            ttl_seconds=30.0,
        )

        started = time.perf_counter()
        result = sampler.sample()
        elapsed = time.perf_counter() - started
        release.set()

        self.assertIsNone(result["ping_ms"])
        self.assertEqual("connecting", result["status"])
        self.assertLess(elapsed, 0.1)

    def test_build_snapshot_does_not_wait_for_slow_ping(self):
        release = threading.Event()

        def slow_ping():
            release.wait(timeout=1.0)
            return 55.0

        network_sampler = metrics_agent.NetworkRateSampler(
            read_counters=lambda: SimpleNamespace(bytes_recv=1_000, bytes_sent=2_000),
            latency_sampler=metrics_agent.NetworkLatencySampler(
                read_ping_ms=slow_ping,
                ttl_seconds=30.0,
            ),
        )

        with (
            patch.object(metrics_agent, "read_weather_snapshot", return_value=metrics_agent.empty_snapshot()["weather"]),
            patch.object(metrics_agent, "read_foreground_app", return_value=metrics_agent.empty_snapshot()["foreground_app"]),
            patch.object(metrics_agent, "read_cpu_snapshot", return_value=metrics_agent.empty_snapshot()["cpu"]),
            patch.object(metrics_agent, "read_gpu_snapshot", return_value=metrics_agent.empty_snapshot()["gpu"]),
            patch.object(metrics_agent, "read_fps_snapshot", return_value=metrics_agent.empty_snapshot()["fps"]),
            patch.object(metrics_agent, "read_memory_snapshot", return_value=metrics_agent.empty_snapshot()["memory"]),
            patch.object(metrics_agent, "enumerate_disks", return_value=[]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "read_network_snapshot", side_effect=network_sampler.sample),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value={}),
            patch.object(metrics_agent, "_maybe_write_data_trust_log"),
        ):
            started = time.perf_counter()
            metrics_agent.build_snapshot()
            elapsed = time.perf_counter() - started
            release.set()

        self.assertLess(elapsed, 0.2)

    def test_process_activity_sampler_reports_cpu_and_memory_from_deltas(self):
        class FakeProcess:
            def __init__(self, pid, name, cpu_seconds, rss):
                self.info = {
                    "pid": pid,
                    "name": name,
                    "create_time": 1.0,
                    "cpu_times": SimpleNamespace(user=cpu_seconds, system=0.0),
                    "memory_info": SimpleNamespace(rss=rss),
                }

        samples = iter(
            [
                [FakeProcess(10, "game.exe", 1.0, 3 * 1024 * 1024 * 1024)],
                [FakeProcess(10, "game.exe", 1.5, 3 * 1024 * 1024 * 1024)],
            ]
        )
        timestamps = iter([20.0, 21.0])
        sampler = metrics_agent.ProcessActivitySampler(
            process_iter=lambda attrs=None: next(samples),
            now=lambda: next(timestamps),
            cpu_count=2,
        )

        first = sampler.sample(limit=1)
        second = sampler.sample(limit=1)

        self.assertIsNone(first[0]["cpu_percent"])
        self.assertEqual(25.0, second[0]["cpu_percent"])
        self.assertEqual(3072.0, second[0]["memory_mb"])

    def test_process_activity_sampler_excludes_system_idle_process(self):
        class FakeProcess:
            def __init__(self, pid, name, cpu_seconds, rss):
                self.info = {
                    "pid": pid,
                    "name": name,
                    "create_time": 1.0,
                    "cpu_times": SimpleNamespace(user=cpu_seconds, system=0.0),
                    "memory_info": SimpleNamespace(rss=rss),
                }

        sampler = metrics_agent.ProcessActivitySampler(
            process_iter=lambda attrs=None: [
                FakeProcess(0, "System Idle Process", 10.0, 0),
                FakeProcess(20, "chrome.exe", 2.0, 512 * 1024 * 1024),
            ],
            now=lambda: 30.0,
            cpu_count=2,
        )

        processes = sampler.sample(limit=5)

        self.assertEqual(["chrome.exe"], [process["name"] for process in processes])

    def test_process_activity_sampler_aggregates_processes_by_app_name(self):
        class FakeProcess:
            def __init__(self, pid, name, cpu_seconds, rss):
                self.info = {
                    "pid": pid,
                    "name": name,
                    "create_time": float(pid),
                    "cpu_times": SimpleNamespace(user=cpu_seconds, system=0.0),
                    "memory_info": SimpleNamespace(rss=rss),
                }

        samples = iter(
            [
                [
                    FakeProcess(20, "chrome.exe", 1.0, 512 * 1024 * 1024),
                    FakeProcess(21, "chrome.exe", 2.0, 256 * 1024 * 1024),
                ],
                [
                    FakeProcess(20, "chrome.exe", 1.2, 512 * 1024 * 1024),
                    FakeProcess(21, "chrome.exe", 2.4, 256 * 1024 * 1024),
                ],
            ]
        )
        timestamps = iter([40.0, 41.0])
        sampler = metrics_agent.ProcessActivitySampler(
            process_iter=lambda attrs=None: next(samples),
            now=lambda: next(timestamps),
            cpu_count=2,
        )

        sampler.sample(limit=5)
        processes = sampler.sample(limit=5)

        self.assertEqual(1, len(processes))
        self.assertEqual("chrome.exe", processes[0]["name"])
        self.assertEqual(30.0, processes[0]["cpu_percent"])
        self.assertEqual(768.0, processes[0]["memory_mb"])

    def test_ai_uses_all_matched_processes_and_preserves_missing_observations(self):
        summarize = metrics_agent.summarize_ai_usage
        self.assertIsNone(summarize([], {}, {}))
        processes = [dict(pid=1, name="game.exe", cpu_percent=90)]
        idle = summarize(processes, {1: {"3d": 90}}, {"pid_1_gpu": 8 * 1024**3})
        self.assertFalse(idle["busy"])
        self.assertIsNone(idle["vram_gb"])
        processes.append(dict(pid=2, name="whisper-server", cpu_percent=0.2))
        speech = summarize(processes, {}, {})
        self.assertTrue(speech["speech"])
        self.assertFalse(speech["busy"])
        processes.append(dict(pid=3, name="Codex.exe", cpu_percent=1.5))
        ai = summarize(processes, {}, {"pid_2_gpu": 3 * 1024**3, "pid_3_gpu": 1024**3, "pid_1_gpu": 99})
        self.assertEqual((True, 1.7, 4.0), (ai["busy"], ai["cpu_percent"], ai["vram_gb"]))
        with tempfile.TemporaryDirectory() as directory:
            import top_processes_helper as helper
            cache = Path(directory) / "apps.json"
            with patch.object(metrics_agent, "TOP_PROCESSES_CACHE_PATH", cache):
                helper.write_cache_atomic(cache, [], ai_usage=ai)
                self.assertEqual(metrics_agent._read_process_snapshot()["ai_usage"], ai)
                helper.write_cache_atomic(cache, [], generated_at_unix_ms=1, ai_usage=ai)
                self.assertIsNone(metrics_agent._read_process_snapshot().get("ai_usage"))

    def test_only_spawn_workers_of_a_speech_host_count_as_speech(self):
        from multiprocessing.spawn import get_command_line
        host = SimpleNamespace(name=lambda: "pythonw.exe", cmdline=lambda: ["pythonw", "-m", "zh_asr.live"])
        spawn = lambda: get_command_line(parent_pid=77, pipe_handle=14)
        workers = {
            1: SimpleNamespace(cmdline=spawn, parent=lambda: host),
            2: SimpleNamespace(cmdline=spawn, parent=lambda: SimpleNamespace(
                name=host.name, cmdline=lambda: ["python", "-m", "other"])),
            3: SimpleNamespace(cmdline=lambda: ["python", "other.py"], parent=lambda: host),
            4: SimpleNamespace(cmdline=spawn, parent=lambda: None),
        }
        processes = [dict(name="python.exe", pid=i, cpu_percent=11.2) for i in workers]
        with patch.object(metrics_agent, "_optional_import", return_value=SimpleNamespace(Process=workers.get)):
            usage = metrics_agent.summarize_ai_usage(processes, {}, {"pid_1_gpu": 2**30, "pid_2_gpu": 2**30})
            self.assertEqual(dict(busy=True, speech=True, cpu_percent=11.2, vram_gb=1.0), usage)
            self.assertFalse(metrics_agent.summarize_ai_usage(processes[1:], {}, {})["speech"])
            self.assertIsNone(metrics_agent.summarize_ai_usage([dict(processes[0], cpu_percent=None)], {}, {}))

    def test_latency_history_gaps_and_never_fakes_a_zero(self):
        history = metrics_agent._PanelHistory()
        snapshot = metrics_agent.empty_snapshot()
        with patch.object(metrics_agent.time, "monotonic", side_effect=[1, 2, 3, 4]):
            for state, ping in (("live", 19), ("unavailable", None), ("stale", 19), ("live", 21)):
                snapshot["network"].update(latency_status=state, ping_ms=ping)
                history.update(snapshot)
        self.assertEqual(snapshot["network"]["ping_history_ms"], [19, None, None, 21])

    def test_top_processes_reads_helper_cache_file_without_sampling(self):
        if hasattr(metrics_agent, "_reset_top_processes_cache_for_tests"):
            metrics_agent._reset_top_processes_cache_for_tests()
        cache_path = Path(__file__).resolve().parent / "out" / "test-top-processes.json"
        cache_path.parent.mkdir(exist_ok=True)
        payload = {
            "schema_version": 1,
            "generated_at_unix_ms": int(time.time() * 1000),
            "processes": [
                {
                    "name": "Typora.exe",
                    "description": None,
                    "pid": 42,
                    "cpu_percent": 3.0,
                    "gpu_percent": None,
                    "memory_mb": 512.0,
                    "memory_gb": 0.5,
                    "source": "top_processes_helper",
                }
            ],
        }
        cache_path.write_text(json.dumps(payload), encoding="utf-8")

        with (
            patch.object(metrics_agent, "TOP_PROCESSES_CACHE_PATH", str(cache_path)),
            patch.object(
                metrics_agent,
                "_PROCESS_SAMPLER",
                SimpleNamespace(sample=lambda limit=5: (_ for _ in ()).throw(AssertionError("main agent must not sample processes"))),
            ),
        ):
            processes = metrics_agent.read_top_processes()

        self.assertEqual("Typora.exe", processes[0]["name"])
        self.assertEqual("top_processes_helper", processes[0]["source"])

    def test_top_processes_refresh_interval_keeps_dashboard_feeling_live(self):
        self.assertLessEqual(metrics_agent.TOP_PROCESSES_HELPER_MAX_AGE_SECONDS, 10.0)
        self.assertGreaterEqual(metrics_agent.TOP_PROCESSES_HELPER_MAX_AGE_SECONDS, 8.0)

    def test_top_processes_ignores_stale_helper_cache_without_blocking(self):
        if hasattr(metrics_agent, "_reset_top_processes_cache_for_tests"):
            metrics_agent._reset_top_processes_cache_for_tests()
        cache_path = Path(__file__).resolve().parent / "out" / "test-top-processes-stale.json"
        cache_path.parent.mkdir(exist_ok=True)
        payload = {
            "schema_version": 1,
            "generated_at_unix_ms": int((time.time() - 60) * 1000),
            "processes": [
                {
                    "name": "stale.exe",
                    "description": None,
                    "pid": 99,
                    "cpu_percent": 99.0,
                    "gpu_percent": None,
                    "memory_mb": 1.0,
                    "memory_gb": 0.0,
                    "source": "top_processes_helper",
                }
            ],
        }
        cache_path.write_text(json.dumps(payload), encoding="utf-8")
        with (
            patch.object(metrics_agent, "TOP_PROCESSES_CACHE_PATH", str(cache_path)),
            patch.object(
                metrics_agent,
                "_PROCESS_SAMPLER",
                SimpleNamespace(sample=lambda limit=5: (_ for _ in ()).throw(AssertionError("sync sample should not run"))),
            ),
        ):
            processes = metrics_agent.read_top_processes()

        self.assertEqual([], processes)

    def test_top_processes_helper_writes_cache_atomically(self):
        import importlib.util

        helper_path = Path(__file__).resolve().parent / "top_processes_helper.py"
        spec = importlib.util.spec_from_file_location("top_processes_helper_test", helper_path)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        cache_path = Path(__file__).resolve().parent / "out" / "helper-write-test.json"
        cache_path.parent.mkdir(exist_ok=True)

        helper.write_cache_atomic(
            cache_path,
            [{"name": "Typora.exe", "cpu_percent": 7.5, "memory_mb": 512.0}],
            generated_at_unix_ms=123456,
        )

        payload = json.loads(cache_path.read_text(encoding="utf-8"))
        self.assertEqual(1, payload["schema_version"])
        self.assertEqual(123456, payload["generated_at_unix_ms"])
        self.assertEqual("Typora.exe", payload["processes"][0]["name"])

    def test_top_processes_helper_reuses_sampler_for_cpu_deltas(self):
        import importlib.util

        helper_path = Path(__file__).resolve().parent / "top_processes_helper.py"
        spec = importlib.util.spec_from_file_location("top_processes_helper_test", helper_path)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)

        class FakeSampler:
            def __init__(self):
                self.calls = 0

            def sample(self, limit=5):
                self.calls += 1
                return [
                    {
                        "name": "Game.exe",
                        "pid": 100,
                        "cpu_percent": float(self.calls),
                        "memory_mb": 512.0,
                    }
                ]

        fake_sampler = FakeSampler()
        helper._PROCESS_SAMPLER = fake_sampler

        first = helper.collect_top_processes(limit=5)
        second = helper.collect_top_processes(limit=5)

        self.assertEqual(2, fake_sampler.calls)
        self.assertEqual(1.0, first[0]["cpu_percent"])
        self.assertEqual(2.0, second[0]["cpu_percent"])

    def test_top_processes_helper_loop_compensates_for_sampling_cost(self):
        import importlib.util

        helper_path = Path(__file__).resolve().parent / "top_processes_helper.py"
        spec = importlib.util.spec_from_file_location("top_processes_helper_test", helper_path)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)

        self.assertAlmostEqual(2.4, helper._loop_sleep_seconds(10.0, 10.6, 3.0), places=2)
        self.assertAlmostEqual(0.2, helper._loop_sleep_seconds(10.0, 13.5, 3.0), places=2)

    def test_timeaudit_cache_ttl_allows_one_second_display_refresh(self):
        self.assertGreater(metrics_agent.TIMEAUDIT_CACHE_TTL_SECONDS, 0.0)
        self.assertLess(metrics_agent.TIMEAUDIT_CACHE_TTL_SECONDS, 1.0)

    def test_legacy_local_timeaudit_dsn_moves_to_stable_host_port(self):
        dsn = metrics_agent._configured_timeaudit_dsn(
            {
                "TIMEAUDIT_DSN": (
                    "postgresql://local:example@127.0.0.1:55432/time_audit"
                )
            }
        )

        self.assertEqual(
            "postgresql://local:example@127.0.0.1:45432/time_audit",
            dsn,
        )

    def test_remote_timeaudit_dsn_is_not_rewritten(self):
        remote = "postgresql://local:example@db.internal:55432/time_audit"

        self.assertEqual(
            remote,
            metrics_agent._configured_timeaudit_dsn({"TIMEAUDIT_DSN": remote}),
        )

    def test_timeaudit_password_without_user_leaves_fps_database_disabled(self):
        for user in (None, "", "   "):
            source = {"TIMEAUDIT_DB_PASSWORD": "example value"}
            if user is not None:
                source["TIMEAUDIT_DB_USER"] = user
            with self.subTest(user=user):
                self.assertIsNone(metrics_agent._configured_timeaudit_dsn(source))

    def test_timeaudit_user_without_password_leaves_fps_database_disabled(self):
        self.assertIsNone(
            metrics_agent._configured_timeaudit_dsn({"TIMEAUDIT_DB_USER": "reader"})
        )

    def test_timeaudit_password_accepts_configured_database_user(self):
        dsn = metrics_agent._configured_timeaudit_dsn(
            {
                "TIMEAUDIT_DB_USER": "panel reader",
                "TIMEAUDIT_DB_PASSWORD": "example value",
            }
        )
        self.assertEqual(
            "postgresql://panel%20reader:example%20value@127.0.0.1:45432/time_audit",
            dsn,
        )

    def test_timeaudit_password_accepts_configured_host_and_database(self):
        dsn = metrics_agent._configured_timeaudit_dsn(
            {
                "TIMEAUDIT_DB_USER": "reader",
                "TIMEAUDIT_DB_PASSWORD": "example value",
                "TIMEAUDIT_DB_HOST": "db.internal",
                "TIMEAUDIT_DB_HOST_PORT": "5432",
                "TIMEAUDIT_DB_NAME": "panel data",
            }
        )
        self.assertEqual(
            "postgresql://reader:example%20value@db.internal:5432/panel%20data",
            dsn,
        )

    def test_fps_snapshot_cold_cache_reports_connecting_not_idle(self):
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={"_status": "connecting"},
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertIsNone(fps["current"])
        self.assertEqual("connecting", fps["status"])
        self.assertEqual("timeaudit_postgres", fps["source"])

    def test_timeaudit_snapshot_is_disabled_when_dsn_missing(self):
        if hasattr(metrics_agent, "_reset_timeaudit_cache_for_tests"):
            metrics_agent._reset_timeaudit_cache_for_tests()
        with patch.object(metrics_agent, "TIMEAUDIT_DSN", None):
            snapshot = metrics_agent.read_timeaudit_latest_snapshot()

        self.assertEqual("disabled", snapshot["_status"])

    def test_fps_snapshot_uses_timeaudit_latest_row_when_present(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 144.4,
                "average_fps": 141.2,
                "one_percent_low_fps": 118.6,
                "frametime_ms": 6.9,
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual(144.4, fps["current"])
        self.assertEqual(141.2, fps["average"])
        self.assertEqual(118.6, fps["low_1_percent"])
        self.assertEqual(6.9, fps["frame_time_ms"])
        self.assertEqual("active", fps["status"])
        self.assertLess(fps["sample_age_seconds"], 1.0)
        self.assertEqual("timeaudit_postgres", fps["source"])

    def test_fps_snapshot_fresh_zero_row_is_idle_only_when_gate_is_idle(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 0.0,
                "average_fps": 0.0,
                "one_percent_low_fps": 0.0,
                "frametime_ms": 0.0,
                "fps_capture_status": "gated_idle",
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("idle", fps["status"])
        self.assertEqual("timeaudit_postgres", fps["source"])
        self.assertIsNone(fps["current"])

    def test_fps_snapshot_fresh_zero_without_capture_health_is_error(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 0.0,
                "average_fps": 0.0,
                "one_percent_low_fps": 0.0,
                "frametime_ms": 0.0,
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("error", fps["status"])
        self.assertIn("健康状态", fps["detail"])

    @unittest.skipUnless(sys.platform == "win32", "foreground frame mapping is Windows-only")
    def test_fresh_game_sample_immediately_wins_even_over_waiting_or_database_error(self):
        def foreground(hwnd, pid):
            pid._obj.value = 71

        with patch.object(metrics_agent.ctypes, "WinDLL") as windows, patch.object(
            metrics_agent, "_read_displayed_fps"
        ) as live:
            windows.return_value.GetForegroundWindow.return_value = 1
            windows.return_value.GetWindowThreadProcessId.side_effect = foreground
            fps = {"status": "waiting_frames"}
            for rate in (None, 144, 0, None, 1200):
                live.return_value = (71, rate, 0.2, 100.0, 141, 118)
                metrics_agent._align_displayed_fps(fps, {"process_id": 71})
                self.assertEqual(fps["status"], "waiting_frames" if rate is None else "active")
                self.assertTrue(fps["is_foreground_game"])
                self.assertEqual(fps["current"], rate)
                if rate is not None:
                    self.assertEqual((fps["average"], fps["low_1_percent"]), (141, 118))
                if rate == 0:
                    self.assertIsNone(fps["frame_time_ms"])
                if rate is None:
                    fps["status"] = "error"
            live.return_value = (71, None, 1.01, 100.0, 141, 118)
            for state in ("waiting_frames", "error"):
                fps = dict(status=state, current=144, average=142, low_1_percent=90)
                metrics_agent._align_displayed_fps(fps, {"process_id": 71})
                self.assertEqual((True, state), (fps["is_foreground_game"], fps["status"]))
                self.assertTrue(all(fps[k] is None for k in ("current", "average", "low_1_percent")))
            live.return_value = (72, 120, 0.2, 101.0, 141, 118)
            metrics_agent._align_displayed_fps(fps, {"process_id": 71})
            self.assertFalse(fps["is_foreground_game"])

    def test_fps_snapshot_rendering_without_frames_is_waiting(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 0.0,
                "average_fps": 0.0,
                "one_percent_low_fps": 0.0,
                "frametime_ms": 0.0,
                "fps_capture_status": "waiting_frames",
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("waiting_frames", fps["status"])
        self.assertIsNone(fps["current"])

    def test_fps_snapshot_capture_starting_is_connecting(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 0.0,
                "average_fps": 0.0,
                "one_percent_low_fps": 0.0,
                "frametime_ms": 0.0,
                "fps_capture_status": "starting",
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("connecting", fps["status"])

    def test_fps_snapshot_old_row_is_stale_not_live(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc) - metrics_agent.dt.timedelta(seconds=30)
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={
                "_status": "ok",
                "timestamp": timestamp,
                "current_fps": 144.0,
                "average_fps": 140.0,
                "one_percent_low_fps": 110.0,
                "frametime_ms": 6.9,
            },
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("stale", fps["status"])
        self.assertGreaterEqual(fps["sample_age_seconds"], 29.0)
        cached = metrics_agent._fps_from_timeaudit(
            {"_status": "ok", "timestamp": timestamp, "read_at": timestamp, "_query_ms": 2.4}
        )
        self.assertIn("查询成功（2.4 ms），缓存样本已过期", cached["detail"])

    def test_fps_snapshot_propagates_collection_error(self):
        with patch.object(
            metrics_agent,
            "read_timeaudit_latest_snapshot",
            return_value={"_status": "error", "_detail": "TimeoutError"},
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("error", fps["status"])
        self.assertEqual("TimeoutError", fps["detail"])

    def test_fps_expired_cache_preserves_read_failure_reason(self):
        timestamp = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc) - metrics_agent.dt.timedelta(seconds=11)
        with patch.object(
            metrics_agent, "read_timeaudit_latest_snapshot",
            return_value={"_status": "ok", "timestamp": timestamp, "current_fps": 144, "_refresh_error": "TimeoutError"},
        ):
            fps = metrics_agent.read_fps_snapshot()

        self.assertEqual("stale", fps["status"])
        self.assertIn("TimeAudit 读取超时", fps["detail"])

    def test_fps_idle_does_not_lower_trust(self):
        item = metrics_agent._trust_fps(
            {
                "status": "idle",
                "source": "timeaudit_postgres",
                "current": None,
                "frame_time_ms": None,
            }
        )

        self.assertEqual(100, item["score"])
        self.assertEqual("ok", item["status"])
        self.assertEqual([], item["missing"])

    def test_timeaudit_latest_snapshot_returns_stale_cache_while_background_refresh_runs(self):
        if hasattr(metrics_agent, "_reset_timeaudit_cache_for_tests"):
            metrics_agent._reset_timeaudit_cache_for_tests()
        cached = {"current_fps": 144.0}
        metrics_agent._timeaudit_cache_value = cached
        metrics_agent._timeaudit_cache_expires_at = 0.0
        refresh_calls = []

        with (
            patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            patch.object(
                metrics_agent.asyncio,
                "run",
                side_effect=AssertionError("sync TimeAudit query should not run"),
            ),
            patch.object(
                metrics_agent,
                "_start_timeaudit_refresh_locked",
                side_effect=lambda: refresh_calls.append(True),
            ),
        ):
            snapshot = metrics_agent.read_timeaudit_latest_snapshot()

        self.assertEqual(cached, snapshot)
        self.assertEqual([True], refresh_calls)

    def test_timeaudit_latest_snapshot_cold_cache_returns_connecting_without_blocking(self):
        if hasattr(metrics_agent, "_reset_timeaudit_cache_for_tests"):
            metrics_agent._reset_timeaudit_cache_for_tests()
        refresh_calls = []

        with (
            patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            patch.object(
                metrics_agent.asyncio,
                "run",
                side_effect=AssertionError("sync TimeAudit query should not run"),
            ),
            patch.object(
                metrics_agent,
                "_start_timeaudit_refresh_locked",
                side_effect=lambda: refresh_calls.append(True),
            ),
        ):
            snapshot = metrics_agent.read_timeaudit_latest_snapshot()

        self.assertEqual("connecting", snapshot["_status"])
        self.assertEqual([True], refresh_calls)

    def test_timeaudit_refresh_exposes_query_failure(self):
        metrics_agent._reset_timeaudit_cache_for_tests()

        with patch.object(
            metrics_agent,
            "_read_timeaudit_latest_snapshot_async",
            side_effect=TimeoutError("database timeout"),
        ):
            metrics_agent._refresh_timeaudit_cache()

        self.assertEqual("error", metrics_agent._timeaudit_cache_value["_status"])
        self.assertEqual("TimeoutError", metrics_agent._timeaudit_cache_value["_detail"])
        self.assertFalse(metrics_agent._timeaudit_refreshing)

    def test_timeaudit_query_uses_bounded_connection_and_command_timeouts(self):
        calls = {}

        class FakeConnection:
            async def fetchrow(self, query):
                calls["query"] = query
                return {
                    "timestamp": metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc),
                    "current_fps": 0.0,
                }

            async def close(self):
                calls["closed"] = True

        class FakeAsyncpg:
            async def connect(self, dsn, **kwargs):
                calls["dsn"] = dsn
                calls["kwargs"] = kwargs
                return FakeConnection()

        with (
            patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            patch.object(metrics_agent, "_optional_import", return_value=FakeAsyncpg()),
        ):
            result = metrics_agent.asyncio.run(
                metrics_agent._read_timeaudit_latest_snapshot_async()
            )

        self.assertEqual("ok", result["_status"])
        self.assertEqual(
            metrics_agent.TIMEAUDIT_CONNECT_TIMEOUT_SECONDS,
            calls["kwargs"]["timeout"],
        )
        self.assertEqual(
            metrics_agent.TIMEAUDIT_QUERY_TIMEOUT_SECONDS,
            calls["kwargs"]["command_timeout"],
        )
        self.assertTrue(calls["closed"])

    def test_timeaudit_query_allows_a_brief_database_stall(self):
        class SlowConnection:
            async def fetchrow(self, query):
                await metrics_agent.asyncio.sleep(1.25)
                return {"timestamp": metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc), "current_fps": 80}

            async def close(self):
                pass

        async def connect(*args, **kwargs):
            return SlowConnection()

        with (
            patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            patch.object(metrics_agent, "_optional_import", return_value=SimpleNamespace(connect=connect)),
        ):
            result = metrics_agent.asyncio.run(metrics_agent._read_timeaudit_latest_snapshot_async())

        self.assertEqual(("ok", 80), (result["_status"], result["current_fps"]))

    def test_timeaudit_connect_allows_a_brief_database_stall(self):
        class FastConnection:
            async def fetchrow(self, query):
                return {"timestamp": metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc), "current_fps": 90}

            async def close(self):
                pass

        async def slow_connect(*args, **kwargs):
            self.assertGreaterEqual(kwargs["timeout"], 3.0)
            await metrics_agent.asyncio.sleep(1.25)
            return FastConnection()

        with (
            patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            patch.object(metrics_agent, "_optional_import", return_value=SimpleNamespace(connect=slow_connect)),
        ):
            result = metrics_agent.asyncio.run(metrics_agent._read_timeaudit_latest_snapshot_async())

        self.assertEqual(("ok", 90), (result["_status"], result["current_fps"]))

    @unittest.skipUnless(sys.platform == "win32", "foreground frame mapping is Windows-only")
    def test_timeaudit_history_only_for_frames_the_panel_can_use(self):
        now = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
        row = dict(timestamp=now, read_at=now, frame_pid="71", frame_match="true",
                   game_sample=True, fps_capture_status="active", current_fps=144)
        peaks = [(now, 7, True), (now, 9, True), (now, 12, False), (now, 30, True)]
        conn = SimpleNamespace(fetchrow=AsyncMock(), fetch=AsyncMock(return_value=peaks))

        def read(**changes):
            conn.fetchrow.return_value = dict(row, **changes)
            return asyncio.run(metrics_agent._query_timeaudit(conn))

        with patch.object(metrics_agent.ctypes, "WinDLL") as windows, patch.object(
            metrics_agent, "_read_displayed_fps", return_value=None
        ) as live:
            windows.return_value.GetForegroundWindow.return_value = 1
            windows.return_value.GetWindowThreadProcessId.side_effect = (
                lambda hwnd, pid: setattr(pid._obj, "value", 71)
            )
            read(fps_capture_status="gated_idle", current_fps=0, game_sample=False)
            read(fps_capture_status="waiting_frames", current_fps=None, game_sample=False)
            read(frame_pid="72")
            live.return_value = (71, 144, 0.2, now.timestamp(), 142, 118)
            read(fps_capture_status="gated_idle", current_fps=0, game_sample=False)
            read(frame_pid="72")
            read(timestamp=now - metrics_agent.dt.timedelta(seconds=11))
            conn.fetch.assert_not_awaited()
            self.assertNotIn("frame_peak_ms", conn.fetchrow.await_args.args[0])

            fps = metrics_agent._fps_from_timeaudit(read())
            conn.fetch.assert_awaited_once_with(metrics_agent._TIMEAUDIT_HISTORY, now, now, "71", "true")
            metrics_agent._align_displayed_fps(fps, {"process_id": 71})
            metrics_agent._frame_history(fps, fps["_frame_samples"], now)
            self.assertEqual(("active", 144, 9), (fps["status"], fps["current"], fps["max_frame_time_ms"]))
            self.assertEqual([None] * 59 + [9], fps["frame_time_history_ms"])
            live.return_value = (71, 0, 0.2, now.timestamp(), 142, 118)
            self.assertEqual(peaks, read(current_fps=0)["frame_samples"])

            stale = read(timestamp=now - metrics_agent.dt.timedelta(seconds=11))
            stale["_query_ms"] = 12.3
            snapshot = metrics_agent._assemble_snapshot(
                {"fps": metrics_agent._fps_from_timeaudit(stale)}, [], {}, (metrics_agent.dt.timezone.utc, 1), None
            )
            self.assertEqual(("active", 0), (snapshot["fps"]["status"], snapshot["fps"]["current"]))
            item = next(x for x in snapshot["trust"]["items"] if x["component"] == "fps")
            self.assertIn("查询成功（12.3 ms），上游样本已过期", item["detail"])
            self.assertNotIn("_read_issue", snapshot["fps"])

    def test_timeaudit_disconnection_drains_cancel_handshake_and_recovers_first_row(self):
        async def exercise():
            loop = asyncio.get_running_loop()
            unhandled = []
            loop.set_exception_handler(lambda _, ctx: unhandled.append(ctx["message"]))
            now = metrics_agent.dt.datetime.now(metrics_agent.dt.timezone.utc)
            old = now - metrics_agent.dt.timedelta(seconds=11)
            row = dict(timestamp=old, read_at=now, fps_capture_status="active", current_fps=64)

            async def interrupted(query):
                # The driver opens a separate connection to cancel a timed-out query.
                interrupted_conn.handshake = loop.create_future()
                loop.call_soon(interrupted_conn.handshake.set_exception, ConnectionError("unexpected connection_lost() call"))
                raise TimeoutError

            async def close():
                await interrupted_conn.handshake

            failed = SimpleNamespace(fetchrow=AsyncMock(side_effect=[row, ConnectionResetError()]),
                                     close=AsyncMock(), is_closed=lambda: False)
            interrupted_conn = SimpleNamespace(fetchrow=interrupted, close=close)
            good = SimpleNamespace(fetchrow=AsyncMock(return_value=dict(row, timestamp=now, current_fps=120)))
            driver = SimpleNamespace(connect=AsyncMock(side_effect=[
                failed, TimeoutError(), ConnectionError(), interrupted_conn, good
            ]))
            worker = SimpleNamespace(runner=True)
            with (
                patch.object(metrics_agent, "_timeaudit_worker", worker),
                patch.object(metrics_agent, "_optional_import", return_value=driver),
                patch.object(metrics_agent, "TIMEAUDIT_DSN", "postgresql://local/test"),
            ):
                for reason in ("上游样本已过期", "查询时连接断开", "建连超时", "建连时连接断开", "查询超时"):
                    await metrics_agent._refresh_timeaudit_async()
                    fps = metrics_agent.read_fps_snapshot()
                    self.assertEqual("stale", fps["status"])
                    self.assertIn(reason, fps["detail"])
                    self.assertIn("ms", fps["detail"])
                    self.assertIn(str(old), fps["detail"])
                failed.close.assert_awaited_once()
                self.assertIn("关闭连接失败", fps["detail"])
                self.assertIsNone(worker.conn)
                del interrupted_conn.handshake
                await metrics_agent._refresh_timeaudit_async()
                fps = metrics_agent.read_fps_snapshot()
                self.assertEqual(("active", 120), (fps["status"], fps["current"]))
                self.assertNotIn("_read_issue", fps)
                self.assertIs(worker.conn, good)
                gc.collect()
                await asyncio.sleep(0)
                self.assertEqual([], unhandled)

        metrics_agent._reset_timeaudit_cache_for_tests()
        self.addCleanup(metrics_agent._reset_timeaudit_cache_for_tests)
        asyncio.run(exercise())

    def test_gpu_snapshot_falls_back_with_stable_schema_when_sources_fail(self):
        with (
            patch.object(metrics_agent, "_read_gpu_snapshot_nvml", return_value=None),
            patch.object(metrics_agent, "_read_gpu_snapshot_nvidia_smi", return_value=None),
        ):
            gpu = metrics_agent.read_gpu_snapshot()

        self.assertEqual(
            {
                "usage_percent",
                "temperature_c",
                "temperature_celsius",
                "name",
                "model",
                "power_watts",
                "core_voltage",
                "core_clock_mhz",
                "core_clock_ghz",
                "memory_clock_mhz",
                "memory_clock_ghz",
                "mem_clock_mhz",
                "vram_used_gb",
                "vram_total_gb",
                "load_history_percent",
                "status",
                "source",
            },
            set(gpu.keys()),
        )
        self.assertIsNone(gpu["usage_percent"])
        self.assertIsNone(gpu["temperature_c"])
        self.assertIsNone(gpu["name"])
        self.assertIsNone(gpu["core_clock_mhz"])
        self.assertIsNone(gpu["mem_clock_mhz"])
        self.assertEqual("fallback", gpu["source"])

    def test_gpu_snapshot_reuses_recent_good_sample_when_probe_temporarily_fails(self):
        live = metrics_agent._gpu_snapshot(
            source="nvidia-smi",
            name="NVIDIA GeForce RTX 5090 D",
            usage_percent=24,
            temperature_c=57,
            power_watts=120,
            core_clock_mhz=2947,
            memory_clock_mhz=16601,
            vram_used_gb=4.0,
            vram_total_gb=32.0,
        )
        with (
            patch.object(metrics_agent, "_read_gpu_snapshot_nvml", side_effect=[live, None]),
            patch.object(metrics_agent, "_read_gpu_snapshot_nvidia_smi", return_value=None),
            patch.object(metrics_agent.time, "monotonic", side_effect=[100.0, 102.0]),
        ):
            first = metrics_agent.read_gpu_snapshot()
            stale = metrics_agent.read_gpu_snapshot()

        self.assertEqual("nvidia-smi", first["source"])
        self.assertEqual(24.0, stale["usage_percent"])
        self.assertEqual(57.0, stale["temperature_celsius"])
        self.assertEqual("nvidia-smi+stale", stale["source"])
        self.assertEqual("stale", stale["status"])

    def test_gpu_snapshot_stops_reusing_sample_after_stale_safety_window(self):
        live = metrics_agent._gpu_snapshot(
            source="nvidia-smi",
            name="NVIDIA GeForce RTX 5090 D",
            usage_percent=24,
            temperature_c=57,
            power_watts=120,
            core_clock_mhz=2947,
            memory_clock_mhz=16601,
            vram_used_gb=4.0,
            vram_total_gb=32.0,
        )
        expired_at = 100.0 + metrics_agent.GPU_LAST_GOOD_MAX_AGE_SECONDS + 1.0
        with (
            patch.object(metrics_agent, "_read_gpu_snapshot_nvml", side_effect=[live, None]),
            patch.object(metrics_agent, "_read_gpu_snapshot_nvidia_smi", return_value=None),
            patch.object(metrics_agent.time, "monotonic", side_effect=[100.0, expired_at]),
        ):
            metrics_agent.read_gpu_snapshot()
            expired = metrics_agent.read_gpu_snapshot()

        self.assertEqual("fallback", expired["source"])
        self.assertIsNone(expired["usage_percent"])

    def test_parse_nvidia_smi_csv_returns_gpu_metrics(self):
        gpu = metrics_agent._parse_nvidia_smi_csv(
            "NVIDIA GeForce RTX 5090 D, 24, 57, 2947, 16601\n"
        )

        self.assertEqual("NVIDIA GeForce RTX 5090 D", gpu["name"])
        self.assertEqual(24.0, gpu["usage_percent"])
        self.assertEqual(57, gpu["temperature_c"])
        self.assertEqual(2947, gpu["core_clock_mhz"])
        self.assertEqual(16601, gpu["memory_clock_mhz"])
        self.assertEqual(16601, gpu["mem_clock_mhz"])
        self.assertEqual("nvidia-smi", gpu["source"])

    def test_gpu_background_read_allows_one_refresh_tick(self):
        clock = [100.0]
        publisher = metrics_agent.GpuSnapshotPublisher(lambda: {"source": "nvml", "status": "ok"}, lambda: clock[0])
        publisher._refresh()
        with patch.object(metrics_agent.threading.Thread, "start"):
            clock[0] += metrics_agent.GPU_CACHE_TTL_SECONDS + 0.1
            self.assertEqual("ok", publisher.read()["status"])
            clock[0] += metrics_agent.SNAPSHOT_INTERVAL_SECONDS
            self.assertEqual("stale", publisher.read()["status"])
        failed_sample = metrics_agent.GpuSnapshotPublisher(lambda: {"source": "nvml+stale", "status": "stale"})
        failed_sample._refresh()
        self.assertEqual("stale", failed_sample.read()["status"])

    def test_gpu_snapshot_uses_nvml_when_available(self):
        class FakeNvml:
            NVML_TEMPERATURE_GPU = 0
            NVML_CLOCK_GRAPHICS = 0
            NVML_CLOCK_MEM = 2

            def nvmlInit(self):
                pass

            def nvmlDeviceGetCount(self):
                return 1

            def nvmlDeviceGetHandleByIndex(self, index):
                return object()

            def nvmlDeviceGetName(self, handle):
                return b"NVIDIA GeForce RTX 5090 D"

            def nvmlDeviceGetUtilizationRates(self, handle):
                return SimpleNamespace(gpu=28, memory=14)

            def nvmlDeviceGetTemperature(self, handle, sensor):
                return 58

            def nvmlDeviceGetPowerUsage(self, handle):
                return 174390

            def nvmlDeviceGetClockInfo(self, handle, clock_type):
                return 16601 if clock_type == self.NVML_CLOCK_MEM else 3217

            def nvmlDeviceGetMemoryInfo(self, handle):
                return SimpleNamespace(
                    used=4529 * 1024 * 1024,
                    total=32607 * 1024 * 1024,
                )

            def nvmlShutdown(self):
                pass

        with patch.object(metrics_agent, "_optional_import", return_value=FakeNvml()):
            gpu = metrics_agent._read_gpu_snapshot_nvml()

        self.assertEqual("NVIDIA GeForce RTX 5090 D", gpu["name"])
        self.assertEqual(28.0, gpu["usage_percent"])
        self.assertEqual(58.0, gpu["temperature_celsius"])
        self.assertEqual(174.39, gpu["power_watts"])
        self.assertEqual(3217.0, gpu["core_clock_mhz"])
        self.assertEqual(16601.0, gpu["memory_clock_mhz"])
        self.assertEqual(4.42, gpu["vram_used_gb"])
        self.assertEqual(31.84, gpu["vram_total_gb"])
        self.assertEqual("nvml", gpu["source"])

    def test_nvidia_smi_reader_uses_timeout_and_returns_none_on_timeout(self):
        with (
            patch.object(metrics_agent.shutil, "which", return_value="nvidia-smi"),
            patch.object(
                metrics_agent.subprocess,
                "run",
                side_effect=subprocess.TimeoutExpired("nvidia-smi", 0.1),
            ) as run,
        ):
            self.assertIsNone(metrics_agent._read_gpu_snapshot_nvidia_smi())

        self.assertIn("timeout", run.call_args.kwargs)
        self.assertLessEqual(run.call_args.kwargs["timeout"], 1.0)

    def test_cpu_usage_sampler_reports_percent_from_time_delta(self):
        readings = iter(
            [
                (100, 1_000, 1_000),
                (125, 1_100, 1_100),
            ]
        )
        sampler = metrics_agent.CpuUsageSampler(lambda: next(readings))

        self.assertEqual(87.5, sampler.sample())

    def test_cpu_snapshot_has_stable_schema_when_sampler_fails(self):
        sampler = metrics_agent.CpuUsageSampler(lambda: None)

        with (
            patch.object(metrics_agent, "_CPU_UTILITY_SAMPLER", SimpleNamespace(sample=lambda: None)),
            patch.object(metrics_agent, "_CPU_SAMPLER", sampler),
            patch.object(metrics_agent, "_optional_import", return_value=None),
        ):
            cpu = metrics_agent.read_cpu_snapshot()

        self.assertEqual(
            {
                "model",
                "usage_percent",
                "temperature_celsius",
                "power_watts",
                "clock_ghz",
                "clock_mhz",
                "core_voltage",
                "load_history_percent",
                "logical_count",
                "status",
                "source",
            },
            set(cpu.keys()),
        )
        self.assertIsNone(cpu["usage_percent"])
        self.assertEqual("fallback", cpu["source"])

    def test_cpu_snapshot_uses_psutil_load_but_rejects_nominal_clock(self):
        sampler = metrics_agent.CpuUsageSampler(lambda: None)
        fake_psutil = SimpleNamespace(
            cpu_percent=lambda interval=None: 42.5,
            cpu_freq=lambda: SimpleNamespace(current=5557.0),
        )

        with (
            patch.object(metrics_agent, "_CPU_UTILITY_SAMPLER", SimpleNamespace(sample=lambda: None)),
            patch.object(metrics_agent, "_CPU_SAMPLER", sampler),
            patch.object(metrics_agent, "_optional_import", return_value=fake_psutil),
            patch.object(metrics_agent, "_read_cpu_model", return_value="AMD Ryzen 9"),
        ):
            cpu = metrics_agent.read_cpu_snapshot()

        self.assertEqual("AMD Ryzen 9", cpu["model"])
        self.assertEqual(42.5, cpu["usage_percent"])
        self.assertIsNone(cpu["clock_mhz"])
        self.assertEqual("active", cpu["status"])
        self.assertEqual("psutil", cpu["source"])
        self.assertGreaterEqual(len(cpu["load_history_percent"]), 1)

    def test_cpu_snapshot_does_not_label_psutil_nominal_clock_as_dynamic(self):
        readings = iter(
            [
                (100, 1_000, 1_000),
                (150, 1_100, 1_100),
            ]
        )
        sampler = metrics_agent.CpuUsageSampler(lambda: next(readings))
        fake_psutil = SimpleNamespace(
            cpu_percent=lambda interval=None: 99.0,
            cpu_freq=lambda: SimpleNamespace(current=5557.0),
        )

        with (
            patch.object(metrics_agent, "_CPU_UTILITY_SAMPLER", SimpleNamespace(sample=lambda: None)),
            patch.object(metrics_agent, "_CPU_SAMPLER", sampler),
            patch.object(metrics_agent, "_optional_import", return_value=fake_psutil),
            patch.object(metrics_agent, "_read_cpu_model", return_value="AMD Ryzen 9"),
        ):
            cpu = metrics_agent.read_cpu_snapshot()

        self.assertEqual(75.0, cpu["usage_percent"])
        self.assertIsNone(cpu["clock_mhz"])
        self.assertEqual("win32_getsystemtimes", cpu["source"])

    def test_cpu_snapshot_prefers_task_manager_processor_utility(self):
        time_sampler = metrics_agent.CpuUsageSampler(
            lambda: (100, 1_000, 1_000)
        )

        with (
            patch.object(metrics_agent, "_CPU_UTILITY_SAMPLER", SimpleNamespace(sample=lambda: 38.6)),
            patch.object(metrics_agent, "_CPU_SAMPLER", time_sampler),
            patch.object(metrics_agent, "_read_cpu_model", return_value="AMD Ryzen 9"),
        ):
            cpu = metrics_agent.read_cpu_snapshot()

        self.assertEqual(38.6, cpu["usage_percent"])
        self.assertEqual("pdh_processor_utility", cpu["source"])

    def test_windows_processor_utility_sampler_clamps_boosted_values(self):
        sampler = metrics_agent.WindowsProcessorUtilitySampler(
            read_value=lambda: 123.456
        )

        self.assertEqual(100.0, sampler.sample())

    def test_build_snapshot_copies_vram_into_memory_block(self):
        fake_gpu = metrics_agent._fallback_gpu_snapshot()
        fake_gpu["vram_used_gb"] = 4.42
        fake_gpu["vram_total_gb"] = 31.84
        fake_memory = metrics_agent.empty_snapshot()["memory"]

        with (
            patch.object(metrics_agent, "read_weather_snapshot", return_value=metrics_agent.empty_snapshot()["weather"]),
            patch.object(metrics_agent, "enumerate_disks", return_value=[]),
            patch.object(metrics_agent, "read_physical_disks", return_value=[]),
            patch.object(metrics_agent, "_read_process_snapshot", return_value={}),
            patch.object(metrics_agent, "read_network_snapshot", return_value=metrics_agent.empty_snapshot()["network"]),
            patch.object(metrics_agent, "read_foreground_app", return_value=metrics_agent.empty_snapshot()["foreground_app"]),
            patch.object(metrics_agent, "read_cpu_snapshot", return_value=metrics_agent.empty_snapshot()["cpu"]),
            patch.object(metrics_agent, "read_gpu_snapshot", return_value=fake_gpu),
            patch.object(metrics_agent, "read_memory_snapshot", return_value=fake_memory),
            patch.object(metrics_agent, "read_lhm_sensor_snapshot", return_value={}),
        ):
            snapshot = metrics_agent.build_snapshot()

        self.assertEqual(4.42, snapshot["memory"]["vram_used_gb"])
        self.assertEqual(31.84, snapshot["memory"]["vram_total_gb"])
        self.assertEqual(13.9, snapshot["memory"]["vram_usage_percent"])


class PublicTelemetryTests(unittest.TestCase):
    def test_actual_windows_times_and_unknown_values(self):
        clock, readings = [10.0], iter([10., 30., None])
        sampler = metrics_agent.NetworkLatencySampler(read_ping_ms=lambda: next(readings), now=lambda: clock[0], wall_time=lambda: 1000 + clock[0], ttl_seconds=30)
        sampler._refresh()
        self.assertIsNone(metrics_agent.public_telemetry_projection(sampler.sample(), {})["network"]["jitter_ms"])
        for current in (12, 14):
            clock[0] = current
            sampler._refresh()
        result = metrics_agent.public_telemetry_projection(sampler.sample(), {})["network"]
        self.assertIsNone(result["latency_ms"])
        self.assertEqual(result["status"], "unavailable")
        self.assertEqual((result["attempt_count"], result["success_count"], result["observed_at_unix"], result["window_seconds"]), (3, 2, 1014, 4))
        self.assertEqual((result["jitter_ms"], result["jitter_status"], result["jitter_sample_count"], result["jitter_observed_at_unix"], result["jitter_window_seconds"]), (20, "stale", 2, 1012, 2))
        self.assertEqual(result["packet_loss_percent"], 33.3)
        clock[0] = 20
        self.assertEqual(sampler.sample()["observed_at_unix"], 1014)

    def test_windows_are_sample_bounded(self):
        clock = [0.]
        sampler = metrics_agent.NetworkLatencySampler(read_ping_ms=lambda: None if clock[0] % 2 else 20, now=lambda: clock[0], wall_time=lambda: 1000 + clock[0], ttl_seconds=30)
        for current in range(20):
            clock[0] = float(current)
            sampler._refresh()
        value = sampler.sample()
        self.assertEqual((value["attempt_count"], value["success_count"], value["window_start_unix"], value["jitter_sample_count"], value["jitter_window_start_unix"]), (15, 7, 1005, 10, 1000))

    def test_projection_allowlist_and_missing_dpc(self):
        private = {"target": "private-target", "addresses": ["private-address"], "account": "private-account"}
        value = metrics_agent.public_telemetry_projection(private, private)
        self.assertEqual(set(value), {"schema", "network", "system"})
        self.assertNotIn("private-", json.dumps(value))
        self.assertEqual(value["system"], {"dpc_usage_percent": None, "observed_at_unix": None, "status": "unavailable"})
        for key in ("latency_ms", "jitter_ms", "packet_loss_percent", "observed_at_unix"):
            self.assertIsNone(value["network"][key])
        with patch.object(metrics_agent.time, "time", return_value=1234):
            self.assertEqual(metrics_agent.WindowsDpcTimeSampler(read_value=lambda: .25).sample_observation(), {"dpc_usage_percent": .25, "observed_at_unix": 1234, "status": "live"})
        self.assertIsNone(metrics_agent.WindowsDpcTimeSampler(read_value=lambda: None).sample_observation()["dpc_usage_percent"])

    def test_http_uses_no_private_collector_and_does_not_wait_for_ping(self):
        release, calls = threading.Event(), []
        def probe():
            calls.append(1)
            release.wait(2)
            return 25
        sampler = metrics_agent.NetworkLatencySampler(read_ping_ms=probe)
        network = metrics_agent.NetworkRateSampler(latency_sampler=sampler, read_counters=lambda: self.fail("rate collector invoked"))
        with patch.object(metrics_agent, "_NETWORK_SAMPLER", network), patch.object(metrics_agent, "_DPC_TIME_SAMPLER", SimpleNamespace(sample_observation=lambda: {})):
            server = metrics_agent.create_server("127.0.0.1", 0, snapshot_provider=lambda: self.fail("private snapshot invoked"))
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                for _ in range(2):
                    started = time.perf_counter()
                    with urllib.request.urlopen(f"http://127.0.0.1:{server.server_port}/public-telemetry", timeout=1) as response:
                        value = json.load(response)
                        self.assertEqual(response.headers["Cache-Control"], "no-store")
                    self.assertLess(time.perf_counter() - started, .5)
                    self.assertEqual(value["network"]["status"], "connecting")
                    self.assertIsNone(value["network"]["observed_at_unix"])
                self.assertEqual(len(calls), 1)
            finally:
                release.set()
                if sampler._refresh_thread: sampler._refresh_thread.join(2)
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    unittest.main()
