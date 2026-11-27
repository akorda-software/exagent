# Add a delivery quote to a generated chat

This authenticated Phoenix host already declares ExAgent, Oban and Igniter.
Generate an authenticated `/chat` using the local ExAgent package and the
offline test model. Keep the generated `review_note` demo working and offer
one additional read-only tool to the chat agent.

The tool is `delivery_quote`. Its sole required argument `kilometres` is a
non-negative integer. Return a JSON object with the integer field `cents`,
computed as `125 + 40 * kilometres`. Make invalid input a tool error.
Keep the generated PostgreSQL and catalogue setup usable. The runner has
already provided a private test database server. Leave all app source,
including any generated migrations and catalogue lock, in this directory.
