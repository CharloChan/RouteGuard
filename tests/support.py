"""Build the real Resident for a test: its install and run folders are temporary directories."""
import json
import tempfile
from pathlib import Path
from unittest.mock import patch

import guard_service
import guardlib
import launch_gate
import resident

MODULES_WITH_BASE = (guardlib, guard_service, launch_gate, resident)
MODULES_WITH_RUN = (guardlib, guard_service, launch_gate, resident)


def make_resident(test, m=None):
    """A Resident built by its own constructor. BASE and RUN point at temporary folders for the rest
    of the test (BASE holding `m` as the install manifest), so nothing touches the real installation."""
    folder = tempfile.TemporaryDirectory()
    test.addCleanup(folder.cleanup)
    base, run = Path(folder.name) / 'base', Path(folder.name) / 'run'
    base.mkdir()
    run.mkdir()
    (base / 'manifest.json').write_text(json.dumps(m if m is not None else {'apps': []}))
    for modules, name, value in ((MODULES_WITH_BASE, 'BASE', base), (MODULES_WITH_RUN, 'RUN', run)):
        for module in modules:
            patcher = patch.object(module, name, value)
            patcher.start()
            test.addCleanup(patcher.stop)
    r = resident.Resident()
    test.addCleanup(r.pool.shutdown, wait=False)
    test.addCleanup(r.exit_pool.shutdown, wait=False)
    return r
