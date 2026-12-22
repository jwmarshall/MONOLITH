defmodule Monolith.Mail.WriteWorker do
  @moduledoc "One-shot short mailbox work. Only an already-admitted receipt may execute."
  use Oban.Worker, queue: :gmail, max_attempts: 1
  @impl true
  def timeout(_), do: 125_000

  @impl true
  def perform(%Oban.Job{id: job, args: %{"attempt_id" => id}}), do: run(id, :gmail, job)

  @doc false
  def run(id, lane, job) do
    case Monolith.Mail.perform_write(id, lane, job, actor: %{role: :mail_writer}) do
      {:ok, true} -> :ok
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end
end
