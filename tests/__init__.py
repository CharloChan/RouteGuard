"""Make the daemon, scripts and test helpers importable however the suite is started."""
import sys
from pathlib import Path

_ROOT = Path(__file__).resolve().parent.parent
for _path in (_ROOT / 'daemon', _ROOT / 'scripts', _ROOT / 'tests'):
    if str(_path) not in sys.path:
        sys.path.insert(0, str(_path))
