defmodule DoctorConsumer do
  use Application

  @impl true
  def start(_, _), do: raise("Doctor must leave the consumer stopped")
end

defmodule DoctorConsumer.Repo do
  def query(_, _), do: raise("Doctor must leave the Repo stopped")
end
