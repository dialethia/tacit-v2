# Check a maker machine before creating an account

From the repository root on Linux x86_64, pass an existing local directory on the intended work volume and the total number of members in one lock, including the house. Choose the largest lock you intend to support (2–16). Use a trusted checkout and local paths.

    python3 -I -B taxis/ops/maker_machine.py /var/tmp --members 6
    python3 -I -B taxis/ops/maker_machine.py /var/tmp --members 6 --json

Run as the intended operator. No root required. This separate diagnostic does not run maker scripts, start executables, create directories or accounts, or contact the network. It checks for executable files in the default setup locations and on PATH, including `flock` for concurrency limits and `pgrep` for detecting existing jobs. On Ubuntu and Debian, `procps` provides `pgrep`. Missing dependencies before setup are expected. The local ceremony files and file-check guest are streamed through SHA-256 (about 10.3 GB). SP1_CIRCUIT_DIR and CHECK_ELF select local files as in maker-run.sh. Symlinked final artifact names are rejected.

The prover itself reads `$HOME/.sp1/circuits`. Setting `SP1_CIRCUIT_DIR` changes where this check looks. A pass against a custom directory does not confirm the prover can find the files.

If the report says “memory limit unknown”, check that the process can see its Linux cgroup mounts and limit files. The check stays incomplete until it can establish the limit. A measured shortage instead reports available and required bytes.

The estimates are planning thresholds for one lock. Require 128 decimal GB physical memory subject to visible standard Linux cgroup limits, and free space of at least 110 million KiB or 31.5 decimal GB per member plus 15.5 GB reserve, whichever is larger. Six members require 204.5 GB by this policy. The reserve is a conservative estimate, not a protocol rule. Budget separately for installation, retained shares, other workloads and concurrent locks.

Exit 0 means the static checks passed, 1 means incomplete, 2 means invalid arguments. Presence cannot confirm tool versions, actual locking, hidden container limits, quotas or future resources. No check of seat, gas, live verifier, coordinator, proof generation or network availability. The existing online doctor can create an account. Its WAITING messages still need attention even on success.

Run fixtures with python3 -B taxis/ops/test_maker_machine.py.
