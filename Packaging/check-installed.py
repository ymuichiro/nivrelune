"""After signing, compare every resource and reject extras in the installer."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import payload

local = sys.argv[2:] == ['local']
payload.validate(Path(sys.argv[1]), local=local, signed=True, require_key=not local)
