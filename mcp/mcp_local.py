"""Launch the harness MCP server directly from the source checkout."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "src"))

from tflex_harness.mcp_server import main


if __name__ == "__main__":
    main()
