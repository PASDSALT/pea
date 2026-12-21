defmodule Pea.Model do
  @moduledoc """
  A model identifier, its `Pea.API.Provider` module, and per-call options.

    * `:provider` - a module implementing `Pea.API.Provider`.
    * `:id` - the provider's identifier string for the model.
    * `:opts` - keyword list of call and provider options.

      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 8192)
      {:ok, session} = Pea.start_session(model: model)

  ## Options

  Provider packages may accept additional options; the common ones are:

    * `:max_tokens` - output token ceiling, a positive integer. Defaults to
      `4096`. See `output_limit/1`.
    * `:temperature`, `:top_p`, `:stop_sequences` - inference parameters passed
      through to the request body when set.
    * `:thinking` - extended-thinking configuration map, e.g.
      `%{"type" => "enabled", "budget_tokens" => 1024}`.
    * `:extra_body` - a string-keyed map merged into the request body last.
    * `:base_url`, `:request_id_header`, `:receive_timeout`, `:content_timeout`,
      `:pool_timeout` - per-model overrides of the settings documented in `Pea.Config`.
    * `:credentials` - the provider's credentials struct, read by
      `c:Pea.API.Provider.credentials/1`. Defaults to the `:credentials` key
      under `config :pea, provider`.
    * `:input` - input modalities the model accepts, a list of `:text` and
      `:image`. Defaults to `[:text, :image]`. See `input?/2`.
  """

  @typedoc "A module implementing `Pea.API.Provider`."
  @type provider :: module()

  @enforce_keys [:id, :provider]
  defstruct [:id, :provider, opts: []]

  @default_output_limit 4096
  @default_input [:text, :image]

  @typedoc "A model configuration."
  @type t :: %__MODULE__{id: String.t(), provider: provider(), opts: keyword()}

  @doc """
  Builds a `Pea.Model` struct from a provider module, a non-empty model `id`,
  and call `opts`.

  See [Options](#module-options) for common keys in `opts`.

  ## Examples

      iex> model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      iex> {model.id, model.provider, model.opts}
      {"qwen3-8b", Pea.API.LocalMessages, []}

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 8192).opts
      [max_tokens: 8192]
  """
  @spec new(provider(), String.t(), keyword()) :: t()
  def new(provider, id, opts \\ [])
      when is_atom(provider) and is_binary(id) and id != "" and is_list(opts) do
    %__MODULE__{id: id, provider: provider, opts: opts}
  end

  @doc """
  Returns the maximum number of output tokens for a model response.

  Reads `:max_tokens` from `:opts` (which must be a positive integer when set),
  defaulting to `4096` when unset or `nil`.

  ## Examples

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b") |> Pea.Model.output_limit()
      4096

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: nil) |> Pea.Model.output_limit()
      4096

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", max_tokens: 8192) |> Pea.Model.output_limit()
      8192
  """
  @spec output_limit(t()) :: pos_integer()
  def output_limit(%__MODULE__{opts: opts}), do: limit(Keyword.get(opts, :max_tokens))

  defp limit(nil), do: @default_output_limit
  defp limit(requested) when is_integer(requested) and requested > 0, do: requested

  @doc """
  Returns whether the model accepts `kind` (`:text` or `:image`) as input.

  Reads the `:input` option from `:opts`, which defaults to `[:text, :image]`.
  When a model does not accept `:image`, `Pea.API.stream/2` replaces each run of
  image blocks with the text
  `"[image omitted: the model does not take images]"`.

  ## Examples

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b") |> Pea.Model.input?(:image)
      true

      iex> Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", input: [:text]) |> Pea.Model.input?(:image)
      false
  """
  @spec input?(t(), :text | :image) :: boolean()
  def input?(%__MODULE__{opts: opts}, kind) when kind in [:text, :image],
    do: kind in Keyword.get(opts, :input, @default_input)

  @doc false
  @spec default_output_limit() :: pos_integer()
  def default_output_limit, do: @default_output_limit
end
