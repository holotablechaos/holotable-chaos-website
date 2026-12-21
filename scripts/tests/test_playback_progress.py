"""A saved playback position after a reupload changes an episode's length. Fictional values only.

podcast/playback-progress.js keeps one position per episode NUMBER in the browser. On load it restores a position
only while it is inside the audio (more than 2 s in, and at least 5 s before the end); otherwise it forgets it and
playback starts at the beginning. These tests run the real script against a fake player.
"""

import json
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

HARNESS = r"""
const fs = require("fs");
const vm = require("vm");
const [saved, duration] = JSON.parse(process.argv[1]);
const store = new Map(saved === null ? [] : [["holotable-chaos:episode-progress:v1:3", String(saved)],
                                              ["holotable-chaos:episode-progress-at:v1:3", "1000"]]);
const localStorage = { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) };
const player = { currentTime: 0, duration, readyState: 1, getAttribute: () => "Play episode 3", addEventListener() {} };
const document = { querySelectorAll: () => [player] };
vm.runInNewContext(fs.readFileSync("podcast/playback-progress.js", "utf8"), { document, localStorage, window: { addEventListener() {} } });
console.log(JSON.stringify({ currentTime: player.currentTime, kept: store.has("holotable-chaos:episode-progress:v1:3") }));
"""


def load(saved, duration):
    out = subprocess.run(["node", "-e", HARNESS, json.dumps([saved, duration])], cwd=ROOT, check=True, capture_output=True, text=True)
    return json.loads(out.stdout)


class SavedPositionAfterALengthChange(unittest.TestCase):
    def test_a_position_inside_the_new_length_is_restored(self):
        self.assertEqual(load(100, 600), {"currentTime": 100, "kept": True})      # unchanged or longer reupload
        self.assertEqual(load(100, 300), {"currentTime": 100, "kept": True})      # a shorter reupload, still inside it

    def test_a_position_past_the_new_end_is_forgotten_and_playback_starts_at_the_beginning(self):
        self.assertEqual(load(550, 300), {"currentTime": 0, "kept": False})       # the reupload is shorter than the saved position
        self.assertEqual(load(300, 300), {"currentTime": 0, "kept": False})       # exactly at the new end

    def test_a_position_within_five_seconds_of_the_new_end_is_forgotten(self):
        self.assertEqual(load(296, 300), {"currentTime": 0, "kept": False})
        self.assertEqual(load(295, 300), {"currentTime": 0, "kept": False})
        self.assertEqual(load(294, 300), {"currentTime": 294, "kept": True})

    def test_nothing_saved_starts_at_the_beginning(self):
        self.assertEqual(load(None, 300), {"currentTime": 0, "kept": False})


if __name__ == "__main__":
    unittest.main()
