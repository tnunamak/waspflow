import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
import compress_reaped_lanes as m

TEXT = b"\x1b[31mred\x1b[0m line\n" * 2000 + b"the last line\n"


class Compress(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.lanes = pathlib.Path(self.tmp.name) / "lanes"
        self.scopes = patch.object(m, "get_active_waspflow_scopes", return_value=set())
        self.scopes.start()
        self.addCleanup(self.scopes.stop)

    def lane(self, name, status="reaped", **files):
        lane = self.lanes / name
        lane.mkdir(parents=True)
        transcript = lane / "transcript.log"
        transcript.write_bytes(TEXT)
        os.utime(transcript, (1000, 1000))
        (lane / "state.json").write_text(json.dumps(
            {"status": status, "transcript": str(transcript), "cgroup_scope_receipts": [{"unit": f"waspflow-{name}.scope"}]}))
        return lane

    def run_main(self, *args):
        with patch.object(sys, "argv", ["x", "--lanes-dir", str(self.lanes), *args]), open(os.devnull, "w") as null, patch.object(sys, "stdout", null):
            return m.main()

    def unpack(self, path):
        return subprocess.run(["zstd", "-dcq", str(path)], capture_output=True, check=True).stdout

    def test_reaped_files_are_compressed_whole_and_others_stay(self):
        done, live, parked = self.lane("done"), self.lane("live", "live"), self.lane("parked", "parked")
        (done / ".runtime-rollout.abc").write_bytes(TEXT * 2)
        (done / "git-diff.txt").write_bytes(TEXT)
        self.assertEqual(self.run_main("--apply"), 0)
        self.assertEqual(sorted(p.name for p in done.iterdir()),
                         [".runtime-rollout.abc.zst", "git-diff.txt", "state.json", "transcript.log.zst"])
        self.assertEqual(self.unpack(done / "transcript.log.zst"), TEXT)
        self.assertEqual(self.unpack(done / ".runtime-rollout.abc.zst"), TEXT * 2)
        self.assertEqual((done / "transcript.log.zst").stat().st_mtime, 1000)
        for lane in (live, parked):
            self.assertEqual(sorted(p.name for p in lane.iterdir()), ["state.json", "transcript.log"])
        self.assertEqual(self.run_main("--apply"), 0, "a second run finds nothing to do")

    def test_a_dry_run_changes_nothing(self):
        lane = self.lane("done")
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(sorted(p.name for p in lane.iterdir()), ["state.json", "transcript.log"])

    def assert_kept(self, lane, what):
        result = m.compress(lane / "transcript.log")[0]
        self.assertIn(what, result)
        self.assertTrue((lane / "transcript.log").read_bytes().startswith(TEXT))
        self.assertEqual([p.name for p in lane.iterdir() if p.name.startswith(".compress.")], [])

    def test_a_copy_that_does_not_match_is_thrown_away(self):
        lane = self.lane("done")
        with patch.object(m, "unpacked_digest", return_value="other"):
            self.assert_kept(lane, "did not match")
        self.assertFalse((lane / "transcript.log.zst").exists())

    def test_a_file_that_grows_meanwhile_is_kept(self):
        lane = self.lane("done")
        real = m.unpacked_digest
        def grow(path):
            with (lane / "transcript.log").open("ab") as f:
                f.write(b"more")
            return real(path)
        with patch.object(m, "unpacked_digest", side_effect=grow):
            self.assertIn("kept", m.compress(lane / "transcript.log")[0])
        self.assertEqual((lane / "transcript.log").read_bytes(), TEXT + b"more")
        self.assertFalse((lane / "transcript.log.zst").exists())

    def test_a_lane_in_use_again_is_kept(self):
        lane = self.lane("done")
        with patch.object(m, "get_active_waspflow_scopes", return_value={"waspflow-done.scope"}):
            self.assert_kept(lane, "active systemd scope")

    def test_a_file_that_a_process_still_writes_is_kept(self):
        lane = self.lane("done")
        writer = subprocess.Popen(["sh", "-c", 'exec 3>>"$1"; echo ready; read -r _; echo late >&3', "sh", str(lane / "transcript.log")],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        writer.stdout.readline()
        self.assert_kept(lane, "open for writing")
        writer.communicate(b"\n")
        self.assertEqual((lane / "transcript.log").read_bytes(), TEXT + b"late\n")
        self.assertEqual(m.compress(lane / "transcript.log")[0], "compressed")
        self.assertEqual(self.unpack(lane / "transcript.log.zst"), TEXT + b"late\n")

    def test_a_lane_that_another_command_works_on_is_kept(self):
        lane = self.lane("done")
        locks = self.lanes.parent / "locks"
        locks.mkdir()
        holder = subprocess.Popen(["flock", str(locks / "done.lock"), "sh", "-c", "echo ready; read -r _"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        holder.stdout.readline()
        self.assert_kept(lane, "another waspflow command")
        holder.communicate(b"\n")

    def test_an_older_compressed_copy_is_never_overwritten(self):
        lane = self.lane("done")
        (lane / "transcript.log.zst").write_bytes(b"older")
        self.assert_kept(lane, "exists already")
        self.assertEqual((lane / "transcript.log.zst").read_bytes(), b"older")

    def test_peek_reads_the_compressed_transcript(self):
        self.lane("done")
        self.assertEqual(self.run_main("--apply"), 0)
        env = {**os.environ, "WASPFLOW_HOME": self.tmp.name, "WASPFLOW_TMUX_SESSION": "waspflow-compress-test"}
        done = subprocess.run([str(root / "bin/waspflow"), "peek", "done", "--lines", "2"], capture_output=True, text=True, env=env)
        self.assertEqual((done.returncode, done.stdout), (0, "red line\nthe last line\n"), done.stderr)


sys.argv = [sys.argv[0]]
unittest.main()
