import unittest
from monitor_api import rates, summary, processes


class MonitorTests(unittest.TestCase):
    def test_deltas(self):
        cpu, net = rates((1, 20, 5, {"eth0": (100, 400)}),
                         (3, 120, 80, {"eth0": (400, 200), "wifi": (123, 234)}))
        self.assertEqual(cpu, 25)
        self.assertEqual(net[0]["down"], 150)
        self.assertEqual(net[0]["up"], 0)
        self.assertNotIn("down", net[1])

    def test_linux(self):
        info = summary()
        self.assertGreater(info["memory"], 0)
        self.assertLessEqual(info["available"], info["memory"])
        self.assertGreaterEqual(info["cpu"], 0)
        self.assertLessEqual(info["cpu"], 100)
        rows = processes()["processes"]
        self.assertTrue(rows)
        self.assertEqual(set(rows[0]), {"pid", "name", "cpu", "memory"})
