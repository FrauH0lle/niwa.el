"""Run offline caller checks in the frozen, networkless worker."""

from pathlib import Path
import subprocess
import tempfile
import unittest

import baseline


class Scenarios(unittest.TestCase):
    def test_callers(self):
        with tempfile.TemporaryDirectory() as tmp:
            temp = Path(tmp)
            packages, _ = baseline.snapshot(temp)
            worker = temp / 'checks.el'
            worker.write_text((baseline.HERE / 'scenarios.el').read_text() +
                              '\n(load "/inputs.el")\n' +
                              (baseline.HERE / 'test-scenarios.el').read_text() +
                              '\n(ert-run-tests-batch-and-exit "^niwa-benchmark-run-scenario/")\n')
            subprocess.run(baseline.command(temp, packages, worker), cwd=temp,
                           env=baseline.env(baseline.score([])[0]), check=True, timeout=90)
