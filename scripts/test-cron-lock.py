#!/usr/bin/env python3
"""Test lock cleanup in isolated directories, without a phone or real cron."""
import pathlib
import subprocess
import tempfile
import time
import unittest

SCRIPT = pathlib.Path(__file__).resolve().with_name('timelapse-cron.sh')


class LockTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.state = pathlib.Path(self.temp.name)
        self.lock = self.state / 'execucao.lock'
        self.lock.touch()
        self.inode = self.lock.stat().st_ino

    def holder(self, ignore_term=False, orphan=False):
        body = r'''
exec 9>"$1/execucao.lock"
flock -x 9
if [[ "$2" == yes ]]; then trap '' TERM; fi
if [[ "$3" == yes ]]; then
    sleep 60 &
    echo "$!" > "$1/holder.pid"
else
    echo "$$" > "$1/holder.pid"
    exec sleep 60
fi
'''
        proc = subprocess.Popen(
            ['bash', '-c', body, 'holder', str(self.state),
             'yes' if ignore_term else 'no', 'yes' if orphan else 'no'],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.addCleanup(lambda: proc.wait(timeout=5))
        self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
        marker = self.state / 'holder.pid'
        for _ in range(200):
            if marker.exists():
                break
            time.sleep(0.01)
        self.assertTrue(marker.exists())
        pid = int(marker.read_text())
        if orphan:
            proc.wait(timeout=5)
            def cleanup_child():
                try:
                    import os
                    os.kill(pid, 9)
                except ProcessLookupError:
                    pass
            self.addCleanup(cleanup_child)
        return proc

    def clean(self):
        result = subprocess.run(
            ['bash', '-c', 'source "$1"; ESTADO="$2"; main limpa',
             'test', str(SCRIPT), str(self.state)],
            text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('LOCK_LIMPO', result.stdout)
        self.assertEqual(self.lock.stat().st_ino, self.inode)
        probe = subprocess.run(['flock', '-n', str(self.lock), 'true'])
        self.assertEqual(probe.returncode, 0)
        return result.stdout

    def test_idle_cleanup_is_repeatable_and_preserves_photos(self):
        photo = self.state / 'photo.jpg'
        photo.write_bytes(b'photo')
        (self.state / 'cron.pid').write_text('999999 1\n')
        self.clean()
        self.clean()
        self.assertFalse((self.state / 'cron.pid').exists())
        self.assertEqual(photo.read_bytes(), b'photo')

    def test_stops_active_manual_holder(self):
        holder = self.holder()
        self.clean()
        self.assertEqual(holder.wait(timeout=5), -15)

    def test_forces_holder_ignoring_term(self):
        holder = self.holder(ignore_term=True)
        self.assertIn('LIMPA_FORCANDO', self.clean())
        self.assertEqual(holder.wait(timeout=5), -9)

    def test_releases_lock_inherited_by_orphan(self):
        self.holder(orphan=True)
        self.clean()


if __name__ == '__main__':
    unittest.main()
