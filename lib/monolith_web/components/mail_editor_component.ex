defmodule MonolithWeb.MailEditorComponent do
  @moduledoc "The reader's inline reply editor. Only opaque routing context crosses LiveView."
  use Phoenix.Component

  attr :id, :string, required: true
  attr :binding, :string, required: true
  attr :session_expires_at_ms, :integer, required: true
  attr :resume_link, :string, default: nil

  def editor(assigns) do
    ~H"""
    <section
      id={@id}
      class="mail-editor"
      aria-labelledby={"#{@id}-heading"}
      phx-hook="MailEditor"
      phx-update="ignore"
      data-binding={@binding}
      data-resume-link={@resume_link}
      data-session-expires-at-ms={@session_expires_at_ms}
      spellcheck="false"
    >
      <div data-editor-panel hidden>
        <div class="mail-editor-heading">
          <h2 id={"#{@id}-heading"} data-editor-heading tabindex="-1">Draft</h2>
          <button type="button" class="workspace-action" data-editor-close>Close editor</button>
        </div>
        <p id={"#{@id}-status"} role="status" aria-live="polite" aria-atomic="true" data-editor-status>
        </p>
        <div data-editor-fields hidden>
          <dl class="mail-editor-context" data-editor-context></dl>
          <div class="mail-editor-envelope" data-editor-envelope></div>
          <h3 id={"#{@id}-body"}>Message</h3>
          <p class="mail-muted" data-format-help>
            Select text to format it. Choose a paragraph to change its list style.
          </p>
          <div role="group" aria-label="Message formatting" class="mail-actions" data-editor-tools>
            <button
              :for={
                {kind, label} <- [
                  {"bold", "Bold"},
                  {"italic", "Italic"},
                  {"link", "Add link"},
                  {"ul", "Bulleted list"},
                  {"ol", "Numbered list"},
                  {"p", "Paragraph"},
                  {"add", "Add paragraph"}
                ]
              }
              type="button"
              class="workspace-action"
              data-format={kind}
            >
              {label}
            </button>
          </div>
          <div data-editor-link hidden>
            <label>Link address
            <input type="url" autocomplete="off" spellcheck="false" inputmode="url" data-link-url /></label>
            <button type="button" class="workspace-action" data-link-apply>Apply link</button>
            <button type="button" class="workspace-action" data-link-cancel>Cancel</button>
          </div>
          <div class="mail-editor-body" role="group" aria-labelledby={"#{@id}-body"} data-editor-body>
          </div>
          <fieldset class="mail-editor-files" data-editor-files hidden>
            <legend>Retained files</legend>
          </fieldset>
          <div class="mail-actions mail-editor-footer">
            <button type="button" class="workspace-action primary" data-editor-send>Send</button>
            <button type="button" class="workspace-action" data-editor-retry hidden>Try saving again</button>
          </div>
        </div>
      </div>
    </section>
    """
  end
end
