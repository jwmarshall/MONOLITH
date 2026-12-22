defmodule Monolith.Mail.WriteProvider do
  @moduledoc """
  Private mailbox provider contract, called only inside a registered Google socket owner.
  Observations do not change Gmail. Effects are one-shot: `:unknown` is terminal and
  must never be translated into an Oban retry or a second provider submission.
  Provider credentials are confined to the adapter/gate boundary.
  """
  @type observation :: :labels | :send_as | :draft_revision | :raw_message | :raw_draft
  @type effect ::
          :create_label
          | :apply_label
          | :important
          | :spam
          | :trash
          | :star
          | :create_draft
          | :update_draft
          | :send_draft
  @type seal :: %{
          required(:segments) => [binary()],
          required(:byte_length) => pos_integer(),
          required(:sha256) => binary(),
          optional(atom()) => term()
        }
  @type observed ::
          [%{id: binary(), name: binary()}]
          | [%{email: binary(), primary: boolean(), default: boolean(), accepted: boolean()}]
          | %{
              required(:message_id) => binary(),
              required(:thread_id) => binary(),
              optional(:draft_id) => binary(),
              optional(:segments) => [binary()]
            }
  @type receipt :: %{
          optional(:label_id) => binary(),
          optional(:draft_id) => binary(),
          optional(:message_id) => binary(),
          optional(:thread_id) => binary()
        }
  @callback observe(binary(), observation(), map()) :: {:ok, observed()} | {:error, atom()}
  @callback effect(binary(), effect(), map()) :: {:ok, receipt()} | {:error, atom()} | :unknown
  @callback prepare([binary()], map()) :: {:ok, map()} | {:error, atom()}
  @callback validate(map(), map()) :: :ok | {:error, atom()}
  @callback encoded_size(map(), map()) :: {:ok, pos_integer()} | {:error, atom()}
  @callback seal(map(), map()) :: {:ok, seal()} | {:error, atom()}
end
