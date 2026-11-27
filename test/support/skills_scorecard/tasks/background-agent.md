# Background agent

Implement `Example.Background.agent(model, jobs, worker_agent)`. Give the
parent a tool called `summarize` that submits the supplied worker agent in
the background with the caller's prompt and immediately returns a job
receipt. The parent keeps running. Expose the built-in status tools and
confine queries to the supplied Jobs process. The app can wait on the
original receipt to retrieve the worker's result.
