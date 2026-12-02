"""Runs scripts/hpc_snapshot.py from bytecode Python keeps between runs.

Leeds HPC Monitor runs the collector for each cluster on every refresh. Run
as a script, hpc_snapshot.py is compiled anew each time (about 7 ms of the
~60 ms a run costs on the Mac); imported, Python keeps its compiled form in
the folder that `-X pycache_prefix` names (the app passes
.runtime/pycache) and recompiles only after the file changes. Arguments,
output and exit status are exactly those of running hpc_snapshot.py itself.
"""

import sys

import hpc_snapshot

sys.argv[0] = hpc_snapshot.__file__
sys.exit(hpc_snapshot.main())
