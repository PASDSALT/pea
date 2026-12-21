defmodule Pea.API.LoopbackServer do
  @moduledoc """
  Serves scripted HTTP responses over a real loopback socket, for tests.

  Depends on `:gen_tcp` only. Pass the returned `base_url` as the model's
  `:base_url` and the whole request path runs against it.

      capture = File.read!("test/fixtures/llama_cpp_messages_haiku.sse")

      {:ok, server} =
        Pea.API.LoopbackServer.start(script: Pea.API.LoopbackServer.sse(capture, chunk_size: 7))

      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", base_url: server.base_url)
      {:ok, message} = Pea.API.collect(context, model)

      assert_receive {:loopback_request, %{method: "POST", path: "/v1/messages"}}

  ## Scripts

  A script is a list of `t:step/0`s run in order. `sse/2`, `eventstream/2`, and
  `error/3` build common ones.

      {:ok, server} =
        Pea.API.LoopbackServer.start(
          script: [
            {:status, 200, [{"content-type", "text/event-stream"}]},
            {:chunks, first_half, 7},
            :abort
          ]
        )

  Responses use `transfer-encoding: chunked` unless the script sets
  `content-length`. TCP may coalesce chunks before the client reads them. Each
  parsed request is sent to `:notify` as `{:loopback_request, request}`.
  """

  @enforce_keys [:pid, :port, :base_url]
  defstruct [:pid, :port, :base_url]

  @type t :: %__MODULE__{pid: pid(), port: :inet.port_number(), base_url: String.t()}

  @typedoc """
  One parsed request. Header names are downcased. `body` is the raw bytes.
  """
  @type request :: %{
          method: String.t(),
          path: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary()
        }

  @typedoc """
  One instruction in a response script.

    * `{:status, status, headers}` - the status line and headers.
    * `{:chunks, body, size}` - the body as HTTP chunks of at most `size` bytes, or
      one chunk for `:whole`.
    * `{:raw, data}` - bytes written verbatim.
    * `{:sleep, ms}` - a pause.
    * `:close` - the zero-length chunk, then a graceful close.
    * `:abort` - an immediate close with no terminator.
    * `:hang` - hold the connection open, sending nothing, until the client closes it.
  """
  @type step ::
          {:status, non_neg_integer(), [{String.t(), String.t()}]}
          | {:chunks, binary(), pos_integer() | :whole}
          | {:raw, binary()}
          | {:sleep, non_neg_integer()}
          | :close
          | :abort
          | :hang

  @eventstream_content_type "application/vnd.amazon.eventstream"
  @sse_content_type "text/event-stream"
  @recv_timeout 5_000

  @doc """
  Starts a server on an ephemeral port and returns its handle.

  The server is linked to the caller and accepts connections in a loop.

  ## Options

    * `:script` - a `t:step/0` list. The shorthands below build one when it is
      absent.
    * `:scripts` - one script per connection, in order. The last one repeats.
      Overrides `:script` and the shorthands.
    * `:status` - status code. Defaults to `200`.
    * `:body` - response body. Defaults to `<<>>`.
    * `:headers` - extra response headers. Defaults to `[]`.
    * `:content_type` - the `content-type` header. Defaults to `text/event-stream`
      for a 200 and `application/json` otherwise.
    * `:chunk_size` - bytes per HTTP chunk, or `:whole`. Defaults to `:whole`.
    * `:notify` - the pid that receives `{:loopback_request, request}`. Defaults to
      `self()`.
  """
  @spec start(keyword()) :: {:ok, t()}
  def start(opts \\ []) do
    notify = Keyword.get(opts, :notify, self())
    scripts = scripts(opts)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true,
        packet: :raw,
        nodelay: true
      ])

    {:ok, port} = :inet.port(listen)
    pid = spawn_link(fn -> accept_loop(listen, scripts, notify) end)

    # Ownership moves to the accepting process so the listen socket closes when it
    # does, rather than lingering until the test process is garbage collected.
    :ok = :gen_tcp.controlling_process(listen, pid)

    {:ok, %__MODULE__{pid: pid, port: port, base_url: "http://127.0.0.1:#{port}"}}
  end

  @doc """
  Returns a loopback port nothing listens on.

  Binds an ephemeral port, reads its number, and closes it.
  """
  @spec unused_port() :: :inet.port_number()
  def unused_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  @doc """
  Builds a script that streams `body` as a 200 with content type
  `application/vnd.amazon.eventstream`. Accepts the `start/1` shorthands.
  """
  @spec eventstream(binary(), keyword()) :: [step()]
  def eventstream(body, opts \\ []) do
    opts
    |> Keyword.merge(status: 200, body: body)
    |> Keyword.put_new(:content_type, @eventstream_content_type)
    |> build_script()
  end

  @doc """
  Builds a script that streams `body` as a 200 with content type `text/event-stream`.
  Accepts the `start/1` shorthands.
  """
  @spec sse(binary(), keyword()) :: [step()]
  def sse(body, opts \\ []) do
    opts
    |> Keyword.merge(status: 200, body: body)
    |> Keyword.put_new(:content_type, @sse_content_type)
    |> build_script()
  end

  @doc """
  Builds a script for a non-200 response with `body`. Accepts the `start/1` shorthands.

  ## Options

    * `:request_id` - value of the request id header. Defaults to
      `"11111111-2222-3333-4444-555555555555"`.
    * `:request_id_header` - name of that header. Defaults to `"request-id"`.
    * `:error_type` - value of an `x-amzn-errortype` header. Omitted by default.
    * `:headers` - more headers, sent after the ones above. Defaults to `[]`.
  """
  @spec error(non_neg_integer(), binary(), keyword()) :: [step()]
  def error(status, body, opts \\ []) do
    error_type = Keyword.get(opts, :error_type)
    request_id = Keyword.get(opts, :request_id, "11111111-2222-3333-4444-555555555555")
    request_id_header = Keyword.get(opts, :request_id_header, "request-id")

    headers =
      [{request_id_header, request_id}] ++
        if(error_type, do: [{"x-amzn-errortype", error_type}], else: []) ++
        Keyword.get(opts, :headers, [])

    build_script(Keyword.merge(opts, status: status, body: body, headers: headers))
  end

  defp scripts(opts) do
    case Keyword.fetch(opts, :scripts) do
      {:ok, [_first | _rest] = scripts} -> scripts
      :error -> [Keyword.get_lazy(opts, :script, fn -> build_script(opts) end)]
    end
  end

  defp build_script(opts) do
    status = Keyword.get(opts, :status, 200)
    body = Keyword.get(opts, :body, <<>>)
    chunk_size = Keyword.get(opts, :chunk_size, :whole)
    headers = content_type(opts, status) ++ Keyword.get(opts, :headers, [])

    [{:status, status, headers}, {:chunks, body, chunk_size}, :close]
  end

  defp content_type(opts, status) do
    [
      {"content-type",
       Keyword.get_lazy(opts, :content_type, fn -> default_content_type(status) end)}
    ]
  end

  defp default_content_type(200), do: @sse_content_type
  defp default_content_type(_status), do: "application/json"

  defp accept_loop(listen, [script | _rest] = scripts, notify) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        serve(socket, script, notify)
        accept_loop(listen, remaining(scripts), notify)

      {:error, :closed} ->
        :ok
    end
  end

  # The last script repeats rather than the list cycling round. A test that scripted
  # two responses and got a third request has code doing something it did not expect,
  # and replaying the first response there — a tool call, say — loops it forever
  # instead of letting the assertion fail.
  defp remaining([_last] = scripts), do: scripts
  defp remaining([_used | rest]), do: rest

  defp serve(socket, script, notify) do
    case read_request(socket) do
      {:ok, request} ->
        send(notify, {:loopback_request, request})
        run(script, socket)

      # The client vanished before finishing its request. Nothing to reply to, and
      # not a failure of the test: closing and waiting for the next connection is
      # the whole of the correct response.
      {:error, _reason} ->
        :gen_tcp.close(socket)
    end
  end

  defp run([], socket), do: :gen_tcp.close(socket)

  defp run([step | rest], socket) do
    case run_step(step, socket) do
      :halt -> :ok
      :ok -> run(rest, socket)
    end
  end

  defp run_step({:status, status, headers}, socket) do
    :gen_tcp.send(socket, head(status, headers))
  end

  defp run_step({:chunks, body, size}, socket) do
    body |> split(size) |> Enum.each(&:gen_tcp.send(socket, chunk(&1)))
  end

  defp run_step({:raw, data}, socket), do: :gen_tcp.send(socket, data)

  defp run_step({:sleep, ms}, _socket) do
    Process.sleep(ms)
    :ok
  end

  defp run_step(:close, socket) do
    # Both results are discarded: the client may already have hung up,
    # and a send/close failure here is indistinguishable from the close we wanted.
    _ = :gen_tcp.send(socket, "0\r\n\r\n")
    _ = :gen_tcp.close(socket)
    :halt
  end

  # linger 0 makes this an RST rather than a FIN, which is the difference between a
  # connection that died and one that was shut down politely. Mint reports the
  # former as a transport error, which is the point of the step.
  defp run_step(:abort, socket) do
    _ = :inet.setopts(socket, linger: {true, 0})
    _ = :gen_tcp.close(socket)
    :halt
  end

  # Held until the peer goes away and not forever: the acceptor serves one connection
  # at a time, so a hang that outlived its client would starve the connection a
  # session opens after abandoning this one. `recv` returns when the client closes.
  defp run_step(:hang, socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _data} -> run_step(:hang, socket)
      {:error, _reason} -> :halt
    end
  end

  defp head(status, headers) do
    headers = headers ++ transfer_encoding(headers)

    encoded = Enum.map_join(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

    "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n#{encoded}\r\n"
  end

  # A script that set its own content-length is describing a non-chunked response
  # and is left alone.
  defp transfer_encoding(headers) do
    if Enum.any?(headers, fn {name, _value} -> String.downcase(name) == "content-length" end) do
      []
    else
      [{"transfer-encoding", "chunked"}]
    end
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(413), do: "Content Too Large"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(500), do: "Internal Server Error"
  # Anthropic's own, and not in any registry. A client that parsed the phrase rather
  # than the code would be broken by it, which is why nothing in Pea does.
  defp reason_phrase(529), do: "Overloaded"
  defp reason_phrase(_status), do: "Status"

  defp chunk(data), do: [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"]

  defp split(<<>>, _size), do: []
  defp split(body, :whole), do: [body]

  # Recursive rather than a binary comprehension: a comprehension's segment size is
  # fixed, so it silently drops a trailing partial chunk — and a fixture truncated
  # by the test harness looks exactly like a decoder that lost the last frame.
  defp split(body, size) when is_integer(size) and size > 0 do
    body |> do_split(size, []) |> Enum.reverse()
  end

  defp do_split(<<>>, _size, acc), do: acc

  defp do_split(body, size, acc) when byte_size(body) <= size, do: [body | acc]

  defp do_split(body, size, acc) do
    <<part::binary-size(^size), rest::binary>> = body
    do_split(rest, size, [part | acc])
  end

  defp read_request(socket) do
    with {:ok, head, rest} <- read_head(socket, <<>>) do
      {method, path, headers} = parse_head(head)
      {:ok, body} = read_body(socket, rest, content_length(headers))

      {:ok, %{method: method, path: path, headers: headers, body: body}}
    end
  end

  defp read_head(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_incomplete] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, @recv_timeout) do
          read_head(socket, acc <> data)
        end
    end
  end

  defp read_body(_socket, acc, length) when byte_size(acc) >= length do
    {:ok, binary_part(acc, 0, length)}
  end

  defp read_body(socket, acc, length) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, @recv_timeout) do
      read_body(socket, acc <> data, length)
    end
  end

  defp parse_head(head) do
    [request_line | header_lines] = String.split(head, "\r\n")
    [method, path | _version] = String.split(request_line, " ")

    {method, path, Enum.map(header_lines, &parse_header/1)}
  end

  # Names are downcased because HTTP header names are case-insensitive and a test
  # asserting on "authorization" should not have to know Finch's capitalisation.
  defp parse_header(line) do
    case String.split(line, ":", parts: 2) do
      [name, value] -> {String.downcase(name), String.trim(value)}
      [name] -> {String.downcase(name), ""}
    end
  end

  defp content_length(headers) do
    case List.keyfind(headers, "content-length", 0) do
      {_name, value} -> String.to_integer(String.trim(value))
      nil -> 0
    end
  end
end
