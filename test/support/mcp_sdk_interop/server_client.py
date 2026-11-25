"""Exercise the ExAgent-hosted endpoint with an already installed official SDK."""
import asyncio
import sys
from importlib.metadata import version

from mcp.client.session import ClientSession
from mcp.client.streamable_http import streamable_http_client


async def main(url):
    assert version("mcp") == "2.2.0"
    async with streamable_http_client(url) as streams:
        async with ClientSession(*streams, read_timeout_seconds=5) as session:
            result = await session.initialize()
            assert result.protocol_version == "2025-06-18"
            await session.send_ping()
            listing = await session.list_tools()
            [echo] = listing.tools
            assert echo.name == "echo"
            assert echo.input_schema["required"] == ["text"]
            assert echo.output_schema["required"] == ["text"]
            text = "line one\n¡hola! 🙂"
            reply = await session.call_tool("echo", {"text": text})
            assert not reply.is_error
            assert reply.structured_content == {"text": text, "actor": "local"}


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1]))
