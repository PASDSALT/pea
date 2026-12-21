defmodule Mix.Tasks.Pea.CaptureTest do
  @moduledoc """
  Pins the offline paths of `mix pea.capture`: `--decode` and `--dry-run`.

  `--decode` is the affordance the fixtures are read with, and a debugging
  affordance nothing exercises rots between uses — it has broken silently at the
  provider seam, where a reduce bound a `{decoder, translator}` tuple as the
  translator, and it has decoded an SSE fixture with the wrong framing because the
  provider was inferred from `--model`. Both were found by a human running the
  task, not by the suite. These tests are what finds them now.

  Only the offline paths are covered: `--decode` and `--dry-run` need no
  credentials and no socket. The capture path is a live request and belongs to the
  live suites. The captures here are llama.cpp's, the provider that ships with
  Pea; a provider package pins its own captures the same way.

  `async: false` because `Mix.shell/0` and the task-run-once cache are both global.
  """

  use ExUnit.Case, async: false

  alias Mix.Tasks.Pea.Capture

  @llama "test/fixtures/llama_cpp_messages_haiku.sse"
  @llama_tools "test/fixtures/llama_cpp_messages_haiku_tools.sse"
  @llama_thinking "test/fixtures/llama_cpp_messages_haiku_thinking.sse"
  @llama_error "test/fixtures/llama_cpp_error_401_invalid_key.json"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      flush()
    end)

    :ok
  end

  # The task calls Mix.Task.run("app.start"), which Mix runs at most once per
  # invocation of mix. Re-enabling keeps a second test in this file from silently
  # taking a different path than the first.
  defp run(argv) do
    Mix.Task.reenable("app.start")
    Capture.run(argv)
    output()
  end

  defp output do
    receive_all() |> Enum.join("\n")
  end

  defp receive_all(acc \\ []) do
    receive do
      {:mix_shell, level, [message]} when level in [:info, :error] ->
        receive_all([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp flush, do: receive_all()

  describe "--decode replays a capture through the provider named" do
    test "decodes a capture with no --model at all" do
      out = run(["--decode", @llama, "--provider", "local_messages"])

      assert out =~ ~s(provider "local_messages")
      refute out =~ "decode failed"

      # The three printed sections, which are what a reader came for.
      assert out =~ ~r/\d+ protocol event\(s\)/
      assert out =~ ~r/\d+ event\(s\)/
      assert out =~ "terminal: :message_end"
    end

    test "decodes through the provider named, whatever the model says" do
      # --provider chooses the decoder; --model names the id the message is
      # attributed to and nothing else. A framing inferred from the model id is how
      # an SSE fixture ends up read by the wrong decoder.
      out = run(["--decode", @llama, "--provider", "local_messages", "--model", "qwen3-1.7b"])

      assert out =~ ~s(provider "local_messages")
      refute out =~ "decode failed"
      assert out =~ "attributed to qwen3-1.7b"
      assert out =~ "terminal: :message_end"
    end

    test "decodes every llama.cpp capture in test/fixtures without a failure" do
      captures = Path.wildcard("test/fixtures/llama_cpp_*.sse")
      assert length(captures) >= 3

      for path <- captures do
        out = run(["--decode", path, "--provider", "local_messages"])

        refute out =~ "decode failed", "#{path}: #{out}"
        refute out =~ "translation failed", "#{path}: #{out}"
        assert out =~ "terminal: :message_end", "#{path} did not reach a terminal message_end"
      end
    end

    test "reaches a message with content and usage" do
      # A decode that produces no content is a pass on the assertions above and
      # still useless, so the output is checked for the two things it exists to show.
      out = run(["--decode", @llama, "--provider", "local_messages"])

      assert out =~ "Pea.Content.Text"
      assert out =~ "usage: %Pea.Usage"
      refute out =~ "no usage reported"
    end

    test "shows tool-call content for the tools capture" do
      out = run(["--decode", @llama_tools, "--provider", "local_messages"])

      assert out =~ "Pea.Content.ToolCall"
      assert out =~ "get_weather"
    end

    test "shows thinking content for the llama.cpp thinking capture" do
      # The only capture of a reasoning model in the fixtures, and the reason it is
      # here: `thinking_delta` and `signature_delta` are a path the other captures
      # do not take, and llama-server sends a signature of `""` rather than omitting
      # the field.
      out = run(["--decode", @llama_thinking, "--provider", "local_messages"])

      assert out =~ "Pea.Content.Thinking"
      assert out =~ "terminal: :message_end"
    end

    test "reports the byte count and that it fed one byte at a time" do
      out = run(["--decode", @llama, "--provider", "local_messages"])

      assert out =~ "#{File.stat!(@llama).size} bytes"
      assert out =~ "one at a time"
    end
  end

  describe "--decode with an explicit --model" do
    test "attributes the message to the id it was given, with no catalog lookup" do
      # The id goes on the message verbatim. A capture made against an id no catalog
      # holds is the ordinary case for a local server, so a lookup here would refuse
      # to decode files the suite ships.
      out =
        run([
          "--decode",
          @llama,
          "--provider",
          "local_messages",
          "--model",
          "nothing-like-this"
        ])

      assert out =~ "attributed to nothing-like-this"
      assert out =~ "terminal: :message_end"
      refute out =~ "decode failed"
    end

    test "no --model names the provider instead of inventing an id" do
      out = run(["--decode", @llama, "--provider", "local_messages"])

      assert out =~ "attributed to local_messages (unnamed)"
    end
  end

  describe "--provider names a module" do
    test "a bare name reaches the provider under Pea.API" do
      out = run(["--decode", @llama, "--provider", "local_messages"])

      assert out =~ ~s(provider "local_messages")
      assert out =~ "local_messages (unnamed)"
      assert out =~ "terminal: :message_end"
      refute out =~ "decode failed"
    end

    test "a full module name reaches the same provider" do
      out = run(["--decode", @llama, "--provider", "Pea.API.LocalMessages"])

      assert out =~ ~s(provider "local_messages")
      assert out =~ "terminal: :message_end"
    end

    test "--decode without --provider raises rather than guessing" do
      error = assert_raise Mix.Error, fn -> run(["--decode", @llama]) end

      assert error.message =~ "--provider is required"
    end

    test "a name that is no module in this build says so" do
      error =
        assert_raise Mix.Error, fn -> run(["--decode", @llama, "--provider", "localmessages"]) end

      assert error.message =~ "no module Pea.API.Localmessages"
      assert error.message =~ "local_messages"
    end

    test "a module that is not a provider says so" do
      error =
        assert_raise Mix.Error, fn -> run(["--decode", @llama, "--provider", "Pea.Model"]) end

      assert error.message =~ "does not declare @behaviour Pea.API.Provider"
    end
  end

  describe "--decode on something that is not a streaming capture" do
    test "ends in a terminal error rather than a crash" do
      # A non-200 body is JSON, not a framing. An SSE decoder buffers it as an
      # unterminated event, so what the task reports is the truncated message —
      # reported the way a real request would report it, rather than by a framing
      # sniffed off the file, which would be this task guessing the answer to a
      # question only the operator can settle.
      out = run(["--decode", @llama_error, "--provider", "local_messages"])

      assert out =~ "0 protocol event(s)"
      assert out =~ "terminal: :error"
    end

    test "raises rather than crashing on a file that does not exist" do
      assert_raise File.Error, fn ->
        run(["--decode", "test/fixtures/nope.sse", "--provider", "local_messages"])
      end
    end
  end

  describe "--dry-run" do
    test "prints a URL and a body, needing no credentials and no server" do
      out = run(["--dry-run", "--provider", "local_messages", "--model", "qwen3"])

      assert out =~ "Pea.API.LocalMessages"
      assert out =~ "/v1/messages"
      assert out =~ ~s("messages")
      assert out =~ "haiku about recursion"
    end

    test "the body it prints is valid JSON" do
      body =
        ["--dry-run", "--provider", "local_messages", "--model", "qwen3"]
        |> run()
        |> String.split("\n")
        |> List.last()

      assert {:ok, %{}} = JSON.decode(body)
    end

    test "--tools adds the declaration and swaps the prompt" do
      out = run(["--dry-run", "--provider", "local_messages", "--model", "qwen3", "--tools"])

      assert out =~ "get_weather"
      assert out =~ "weather in Melbourne"

      # The default prompt, not the bare word "haiku" — that is in the model id.
      refute out =~ "haiku about recursion"
    end

    test "prints a local Messages request for --provider local_messages, with nothing looked up" do
      # `--model` is an id sent verbatim on every provider, and `--dry-run` is where
      # nothing looks it up: the request is printed rather than sent, so the server
      # never gets a chance to say whether it can serve it.
      out = run(["--dry-run", "--provider", "local_messages", "--model", "my-alias"])

      assert out =~ "Pea.API.LocalMessages"
      assert out =~ "http://127.0.0.1:8000/v1/messages"
      assert out =~ ~s("model":"my-alias")
    end

    test "--base-url reaches the printed URL" do
      out =
        run([
          "--dry-run",
          "--provider",
          "local_messages",
          "--model",
          "my-alias",
          "--base-url",
          "http://127.0.0.1:8081"
        ])

      assert out =~ "http://127.0.0.1:8081/v1/messages"
    end

    test "without --model raises rather than inventing an id" do
      # No provider has a model to default to: which ids a service serves is the
      # service's own answer.
      error = assert_raise Mix.Error, fn -> run(["--dry-run", "--provider", "local_messages"]) end

      assert error.message =~ "--model is required"
      assert error.message =~ "local_messages"
    end

    test "an id spelled the way a cloud provider spells it is still sent" do
      # `claude-haiku-4-5` is a cloud service's name for a model no local server
      # has — and the request is built and sent anyway. Which ids a service serves is
      # that service's answer to give, and llama-server's is a 400 naming the id. A
      # refusal here could only be wrong in the direction that refuses working
      # requests.
      out = run(["--dry-run", "--provider", "local_messages", "--model", "claude-haiku-4-5"])

      assert out =~ "Pea.API.LocalMessages"
      assert out =~ ~s("model":"claude-haiku-4-5")
    end

    test "--prompt overrides the default and survives into the body" do
      out =
        run([
          "--dry-run",
          "--provider",
          "local_messages",
          "--model",
          "qwen3",
          "--prompt",
          "Say hello."
        ])

      assert out =~ "Say hello."
      refute out =~ "haiku about recursion"
    end
  end

  describe "options" do
    test "an unknown switch is rejected rather than ignored" do
      assert_raise OptionParser.ParseError, fn ->
        run(["--dry-run", "--provider", "local_messages", "--nope"])
      end
    end
  end
end
