defmodule Monolith.TestSupport.BackgroundWork do
  @moduledoc false
  import Ecto.Query
  alias Monolith.ConnectionDiagnostics.Worker, as: DiagnosticWorker
  alias Monolith.Mail.{DisconnectWorker, ReadWorker}
  alias Monolith.Repo
  alias Oban.Job

  def complete(view) do
    # Complete only operations actually observed by this view. Sibling mail
    # reads, accepted sends, other diagnostics and paid renders stay untouched.
    Enum.each(1..3, fn _ ->
      assigns = :sys.get_state(view.pid).socket.assigns

      for {provider, key} <- [
            google: :google_diagnostic,
            gemini: :gemini_diagnostic,
            github: :github_diagnostic
          ],
          %{id: id, token: token} <- [assigns[key]] do
        perform_named(DiagnosticWorker, %{"id" => id})
        send(view.pid, {:connection_diagnostic, provider, token})
      end

      for {worker, id} <- mail_operations(assigns[:mail]) do
        perform_named(worker, %{"operation_id" => id})
        send(view.pid, {:mail_operation, id})
      end

      Phoenix.LiveViewTest.render(view)
    end)

    Phoenix.LiveViewTest.render(view)
  end

  def complete_disconnect(id), do: perform_named(DisconnectWorker, %{"operation_id" => id})

  defp mail_operations(nil), do: []

  defp mail_operations(mail) do
    [
      {ReadWorker, mail[:task]},
      {DisconnectWorker, command_id(mail[:command])},
      {ReadWorker, credential_id(mail[:credential_check])}
    ]
    |> Enum.filter(fn {_, id} -> is_binary(id) end)
    |> Enum.uniq()
  end

  defp perform_named(worker, args) do
    name = Oban.Worker.to_string(worker)

    query =
      from j in Job,
        where:
          j.worker == ^name and j.args == ^args and
            j.state in ["available", "scheduled", "retryable"],
        limit: 1

    case Repo.one(query) do
      nil ->
        :ok

      job ->
        now = DateTime.utc_now()

        job =
          job
          |> Ecto.Changeset.change(
            state: "executing",
            attempted_at: now,
            attempt: job.attempt + 1
          )
          |> Repo.update!()

        :ok = Oban.Testing.perform_job(job, repo: Repo, engine: Oban.Engines.Lite)
        :ok = Oban.Engine.complete_job(Oban.config(), job)
    end
  end

  defp command_id({_account, id}), do: id
  defp command_id(_), do: nil
  defp credential_id({_account, _generation, id}), do: id
  defp credential_id(_), do: nil
end
