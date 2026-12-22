defmodule Monolith.Mail.MediaWorker do
  @moduledoc "ID-only, single-concurrency lane for both small and large editor media."
  use Oban.Worker, queue: :gmail_media, max_attempts: 1
  alias Monolith.Mail.WriteWorker
  @impl true
  def timeout(_), do: 305_000

  @impl true
  def perform(%Oban.Job{id: job, args: %{"attempt_id" => id}}),
    do: WriteWorker.run(id, :gmail_media, job)
end
