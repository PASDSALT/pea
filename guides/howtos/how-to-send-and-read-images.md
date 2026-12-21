# How to send and read images

This guide shows how to include images in user messages and notifications, let a
session inspect image files with `Pea.Tool.Read`, return images from custom
tools, and configure models that do not accept image inputs. You need a running
session; see [How to run an agent session](how-to-run-an-agent-session.md).

## Send an image in a user message or notification

Build a `Pea.Content.Image` block from raw binary bytes and a MIME type
(`"image/png"`, `"image/jpeg"`, `"image/gif"`, or `"image/webp"`) using
`Pea.Content.image/2`. Pass a list of `t:Pea.Content.t/0` blocks to
`Pea.Message.user/2` and send the message with `Pea.send/2`:

```elixir
png = File.read!("priv/screenshots/checkout.png")

message =
  Pea.Message.user([
    Pea.Content.image(png, "image/png"),
    Pea.Content.text("What is misaligned in this checkout form?")
  ])

:ok = Pea.send(session, message)
```

To send an image from an external event or background job, pass the content
block list directly to `Pea.notify/3`:

```elixir
:ok =
  Pea.notify(
    session,
    [
      Pea.Content.image(png, "image/png"),
      Pea.Content.text("Visual regression detected on /checkout.")
    ],
    source: "ci"
  )
```

## Let the model read image files with Pea.Tool.Read

When `Pea.Tool.Read` is included in a session's `:tools`, it inspects the magic
bytes at the start of each file. If the file is a PNG, JPEG, GIF, or WebP
image, `Pea.Tool.Read` returns a `Pea.Content.Text` caption block (with the path,
MIME type, pixel dimensions, and byte size) followed by a `Pea.Content.Image`
block.

By default, `Pea.Tool.Read` accepts images up to `3_750_000` bytes and at most
`8000` pixels on a side. Override `:max_image_bytes` on the tool tuple to raise
or lower the byte limit:

```elixir
{:ok, session} =
  Pea.start_session(
    tools: [{Pea.Tool.Read, max_image_bytes: 5_000_000}],
    root: File.cwd!(),
    model: Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
  )

:ok = Pea.send(session, "Compare mockup.png with screenshot.png.")
```

## Return an image from a custom tool

A custom `Pea.Tool` can return image blocks alongside text in the list returned
from `c:Pea.Tool.execute/2`:

```elixir
defmodule MyApp.Tools.Screenshot do
  @behaviour Pea.Tool

  @impl Pea.Tool
  def spec(_opts) do
    Pea.API.ToolDecl.new("screenshot", "Capture a PNG screenshot of a URL.", %{
      "type" => "object",
      "properties" => %{"url" => %{"type" => "string", "minLength" => 1}},
      "required" => ["url"]
    })
  end

  @impl Pea.Tool
  def options, do: []

  @impl Pea.Tool
  def execution_mode, do: :sequential

  @impl Pea.Tool
  def execute(%{"url" => url}, _context) do
    case MyApp.Browser.capture_png(url) do
      {:ok, png_bytes} ->
        {:ok,
         [
           Pea.Content.text("Screenshot of #{url}"),
           Pea.Content.image(png_bytes, "image/png")
         ]}

      {:error, reason} ->
        {:error, "screenshot: #{reason}"}
    end
  end
end
```

When a tool is called from a `Pea.Tool.Codemode` script (`context.caller == :codemode`),
`Pea.Tool.call/3` keeps only `Pea.Content.Text` blocks and drops
`Pea.Content.Image` blocks. `Pea.Tool.Read` returns an error when a script attempts
to read an image file.

## Configure a text-only model

`Pea.Model.new/3` defaults `:input` to `[:text, :image]`. When using a model
that does not accept image inputs, pass `input: [:text]` to `Pea.Model.new/3`:

```elixir
model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M", input: [:text])

Pea.Model.input?(model, :image)
#=> false
```

When `Pea.Model.input?(model, :image)` is `false`:

- `Pea.Tool.Read` refuses to read image files and returns an error to the model
  (`"<path> is an image, and the session's model doesn't take images"`).
- `Pea.API.stream/2` and `Pea.API.collect/3` replace any run of
  `Pea.Content.Image` blocks in the conversation history with a single
  `Pea.Content.Text` block (`"[image omitted: the model does not take images]"`)
  so stored logs containing images can still be resumed with a text-only model.
