defmodule Monolith.Integrations.GmailFlagsTest do
  use ExUnit.Case, async: true
  alias Monolith.Integrations.Google.Message

  test "importance excludes drafts; mixed evidence wins even when some labels are missing" do
    for {labels, result} <- [
          {[["DRAFT", "IMPORTANT"]], "not_applicable"},
          {[["DRAFT", "IMPORTANT"], []], "none"},
          {[["IMPORTANT"], ["DRAFT"]], "all"},
          {[["IMPORTANT"], nil], "unknown"},
          {[[], ["IMPORTANT"], nil], "mixed"}
        ] do
      thread = conversation(labels)
      assert {:ok, %{importance: ^result}} = Message.thread(thread, "thread")
      assert {:ok, %{importance: ^result}} = Message.summary(thread, "thread")
    end
  end

  test "missing labels never imply unstarred or eligible to reply" do
    assert {:ok, %{messages: [star, unstar, unknown]}} =
             Message.thread(conversation([["STARRED"], [], nil]), "thread")

    assert %{starred: true, draft: false} = star
    assert %{starred: false, draft: false} = unstar
    assert %{starred: nil, draft: nil} = unknown
  end

  defp conversation(labels) do
    messages =
      for {flags, id} <- Enum.with_index(labels) do
        row = %{"id" => "message-#{id}", "payload" => %{"headers" => []}}
        if flags, do: Map.put(row, "labelIds", flags), else: row
      end

    %{"id" => "thread", "messages" => messages}
  end
end
