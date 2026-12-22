defmodule Monolith.TestMailWrite do
  @moduledoc false
  alias Monolith.Mail.{DraftBuffer, DraftLink, WriteAttempt, WriteExecution}
  alias Monolith.Mail.WriteStore, as: S

  # Creates only synthetic metadata at the barrier immediately before a wire call.
  # The real registry, socket gate, scope resolver and provider checks remain in place.
  def with_claim(scope, kind, fun), do: with_owner(scope, kind, :claimed, fun)
  def with_preparing(scope, kind, fun), do: with_owner(scope, kind, :preparing, fun)

  defp with_owner(scope, kind, phase, fun) do
    incarnation = DraftBuffer.incarnation()
    token = S.new_id()

    {:ok, row} =
      S.transaction(fn ->
        row =
          if kind == :send do
            link =
              S.create(DraftLink, :open, %{
                id: S.new_id(),
                account_id: scope.account_id,
                source_message_id: "source-1",
                original_thread_id: scope.original_thread_id,
                kind: :reply
              })

            data = %{
              link_id: link.id,
              handle: S.new_id(),
              epoch: S.new_id(),
              incarnation: incarnation,
              revision: 0,
              observed_message_id: "message-1",
              click_id: S.new_id()
            }

            attrs = %{
              id: S.new_id(),
              link_id: link.id,
              source_message_id: link.source_message_id,
              revision: 0,
              lane: :gmail_media,
              incarnation: incarnation,
              compose_kind: :reply,
              editor_handle_id: data.handle,
              attachment_epoch: data.epoch,
              expected_draft_id: "draft-1",
              expected_message_id: "message-1"
            }

            proof =
              S.admit(scope, Map.merge(attrs, %{kind: :observe_draft, state: :queued}))
              |> S.update(%{
                state: :confirmed,
                terminal_at: S.now(),
                draft_id: "draft-1",
                message_id: "message-1",
                thread_id: scope.original_thread_id
              })

            S.update(link, %{
              gmail_draft_id: proof.draft_id,
              gmail_message_id: proof.message_id,
              disposition: :linked,
              confirmed_revision: 0,
              prerequisite_id: proof.id
            })

            issued = S.issue(scope, Map.put(data, :unchanged_proof_id, proof.id))

            out =
              S.consume(
                scope,
                Map.merge(data, %{intent: issued.intent, send_id: S.new_id(), save_id: S.new_id()})
              )

            S.get(WriteAttempt, out.attempt_id)
          else
            S.admit(scope, %{
              id: S.new_id(),
              lane: :gmail,
              incarnation: incarnation,
              kind: kind,
              state: :queued
            })
            |> S.enqueue()
          end

        S.update(row, %{
          state: phase,
          executor_token: token,
          executor_incarnation: incarnation,
          claimed_at: if(phase == :claimed, do: S.now())
        })
      end)

    key = {WriteExecution, row.id, token}
    :yes = :global.register_name(key, self())

    try do
      fun.(row)
    after
      :global.unregister_name(key)
    end
  end

  def attempt(id), do: S.get(WriteAttempt, id)
end
