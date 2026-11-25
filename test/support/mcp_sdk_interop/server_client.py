"""Exercise the ExAgent-hosted endpoint with an already installed official SDK."""
import asyncio
import sys
from importlib.metadata import version
import mcp_types as types

from mcp.client.session import ClientSession
from mcp.client.streamable_http import streamable_http_client


async def main(url):
    assert version("mcp") == "2.2.0"
    approvals = []
    progress = []

    async def approve(ctx, params):
        assert "echo" in params.message
        approvals.append(params.message)
        return types.ElicitResult(action="accept", content={"approve": True})

    async def advanced(value, total=None, message=None):
        progress.append(value)

    async with streamable_http_client(url) as streams:
        async with ClientSession(*streams, read_timeout_seconds=5, elicitation_callback=approve) as session:
            result = await session.initialize()
            assert result.protocol_version == "2025-06-18"
            await session.send_ping()
            listing = await session.list_tools()
            [echo] = listing.tools
            assert echo.name == "echo"
            assert echo.input_schema["required"] == ["text"]
            assert echo.output_schema["required"] == ["text"]
            text = "line one\n¡hola! 🙂"
            reply = await session.call_tool("echo", {"text": text}, progress_callback=advanced)
            assert not reply.is_error
            assert reply.structured_content == {"text": text, "actor": "local"}
            assert len(approvals) == 1
            assert progress == [0, 1], progress
            [resource] = (await session.list_resources()).resources
            assert (await session.read_resource(resource.uri)).contents[0].text == "offline"
            [prompt] = (await session.list_prompts()).prompts
            assert (await session.get_prompt(prompt.name)).messages[0].content.text == "Review."


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1]))
