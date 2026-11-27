#!/usr/bin/env python3
"""Opt-in real Phoenix/LiveView and Oban/PostgreSQL consumer qualification."""
from __future__ import annotations

import argparse
import tempfile
from pathlib import Path

from gen_live import qualify

ROOT = Path(__file__).resolve().parents[3]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("gen-live",))
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--base-project", type=Path, help="read-only physical ExAgent freeze, never the shared checkout")
    parser.add_argument("--pg-bin", type=Path, help="native PostgreSQL bin directory")
    parser.add_argument("--pg-port", type=int, default=5432, help="port for the private PostgreSQL socket")
    parser.add_argument("--artifacts-parent", type=Path, default=Path(tempfile.gettempdir()))
    args = parser.parse_args()
    if args.list or not args.profile:
        print("gen-live")
        return 0
    if not args.base_project or not args.pg_bin:
        parser.error("explicit --base-project and --pg-bin are required")
    if not 1 <= args.pg_port <= 65535:
        parser.error("--pg-port must be in 1–65535")
    return qualify(args, ROOT)


if __name__ == "__main__":
    raise SystemExit(main())
