"""Serve Streamable HTTP with unmodified authorization middleware from the SDK."""

import asyncio
from importlib.metadata import version
import socket
import sys

from mcp.server.auth.provider import AccessToken
from mcp.server.auth.settings import AuthSettings
from mcp.server.mcpserver import MCPServer
import uvicorn


class LocalVerifier:
    def __init__(self, resource: str) -> None:
        self.resource = resource

    async def verify_token(self, token: str) -> AccessToken | None:
        if token not in ("local-limited", "local-authorized"):
            return None
        return AccessToken(
            token=token,
            client_id="local-probe",
            scopes=["notes:read"] if token == "local-authorized" else [],
            resource=self.resource,
        )


async def main() -> None:
    assert version("mcp") == "2.2.0"

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{listener.getsockname()[1]}/mcp"

        sdk = MCPServer(
            "official-authorization-peer",
            auth=AuthSettings(
                issuer_url="https://issuer.example.test",
                resource_server_url=url,
                validate_token_resource=True,
                required_scopes=["notes:read"],
            ),
            token_verifier=LocalVerifier(url),
        )

        @sdk.tool()
        def echo(text: str) -> str:
            return text

        http = uvicorn.Server(
            uvicorn.Config(sdk.streamable_http_app(json_response=True), log_level="critical")
        )
        serving = asyncio.create_task(http.serve(sockets=[listener]))
        try:
            while not http.started:
                if serving.done():
                    await serving
                    raise RuntimeError("SDK listener exited during startup")
                await asyncio.sleep(0.01)
            print(f"READY {url}", flush=True)
            await asyncio.to_thread(sys.stdin.readline)
        finally:
            http.should_exit = True
            await serving


if __name__ == "__main__":
    asyncio.run(main())
