import json
from itertools import count
import os
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import urllib.request
import metrics_agent as m

class RecoveryTests(unittest.TestCase):
    def test_background_snapshot_advances_with_a_blocked_disk_and_file_writer(self):
        release, disk_blocked, file_blocked = threading.Event(), threading.Event(), threading.Event()
        cpu_values = count(1)
        disk_calls = count()

        def read_disks():
            if next(disk_calls):
                disk_blocked.set()
                release.wait(10)
            return [{"drive": "D:"}]

        def write_files(snapshot):
            file_blocked.set()
            release.wait(10)

        collectors = {"cpu": lambda: {"usage_percent": next(cpu_values)}, "disks": read_disks}
        with (
            patch.object(m, "_snapshot_collectors", return_value=collectors),
            patch.object(m, "read_lhm_sensor_snapshot", return_value={}),
            patch.object(m, "_NETWORK_SAMPLER", SimpleNamespace(sample_latency=dict)),
            patch.object(m, "_DPC_TIME_SAMPLER", SimpleNamespace(sample_observation=dict)),
            patch.object(m, "_publish_snapshot_files", side_effect=write_files),
        ):
            server = m.create_server("127.0.0.1", 0)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                def get(path):
                    with urllib.request.urlopen(f"http://127.0.0.1:{server.server_port}/{path}", timeout=.75) as response:
                        return json.load(response)

                self.assertTrue(disk_blocked.wait(3))
                self.assertTrue(file_blocked.wait(3))
                initial = get("snapshot")
                self.assertEqual([{"drive": "D:"}], initial["disks"])
                deadline = time.monotonic() + 5
                while True:
                    latest = get("snapshot")
                    if not latest["disks"] or time.monotonic() >= deadline:
                        break
                    time.sleep(.1)
                self.assertEqual(initial.keys(), latest.keys())
                self.assertEqual([], latest["disks"])
                self.assertIn({"component": "disks", "error": "采集超时"}, latest["health"]["errors"])
                self.assertGreater(latest["cpu"]["usage_percent"], initial["cpu"]["usage_percent"])
                self.assertGreater(latest["sequence"], initial["sequence"])
                health = get("health")
                self.assertEqual(os.getpid(), health["process_id"])
                self.assertGreaterEqual(health["sequence"], latest["sequence"])
                self.assertLess(health["sample_age_seconds"], 2)
            finally:
                release.set()
                server.shutdown()
                server.server_close()
                thread.join(2)

    def test_health_does_not_call_hardware_provider(self):
        called=[]
        def sample():
            called.append(True)
            raise AssertionError("health must not sample hardware")
        server=m.create_server("127.0.0.1",0,snapshot_provider=sample)
        thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{server.server_port}/health",timeout=1) as response:
                self.assertEqual(json.load(response),{"status":"ok","service":"turzx-metrics"})
            self.assertEqual(called,[])
        finally:
            server.shutdown();server.server_close();thread.join(1)
    def test_slow_gpu_cannot_queue_unbounded_reads(self):
        entered=threading.Event();release=threading.Event();calls=[];clock=[10.0]
        def sample():
            calls.append(1);entered.set();release.wait(2)
            return {"source":"nvml","usage_percent":50,"status":"ok"}
        publisher=m.GpuSnapshotPublisher(sample,now=lambda:clock[0])
        try:
            initial=publisher.read();self.assertEqual(initial["status"],"warming")
            self.assertTrue(entered.wait(1))
            start=time.monotonic()
            for _ in range(25):publisher.read()
            self.assertLess(time.monotonic()-start,.2);self.assertEqual(len(calls),1)
        finally:release.set()
        end=time.monotonic()+1
        while publisher._running and time.monotonic()<end:time.sleep(.01)
        self.assertEqual(publisher.read()["usage_percent"],50)
        clock[0]=11.5
        self.assertIn("stale",publisher.read()["source"])
    def test_occupied_listener_cannot_be_replaced(self):
        first=m.create_server("127.0.0.1",0,snapshot_provider=lambda:{})
        try:
            with self.assertRaises(OSError):m.create_server("127.0.0.1",first.server_port,snapshot_provider=lambda:{})
        finally:first.server_close()
if __name__=="__main__":unittest.main()
