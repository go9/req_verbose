defmodule ReqVerbose do
  @redact ~w(authorization proxy-authorization cookie set-cookie x-api-key x-auth-token
             x-amz-security-token token access_token refresh_token id_token api_key apikey
             api-key key secret client_secret password signature sig x-amz-signature
             x-amz-credential x-goog-signature x-goog-credential)

  @moduledoc """
  Logs the HTTP exchange of a `Req` request, like `curl -v`.

      req = Req.new() |> ReqVerbose.attach()
      Req.post!(req, url: "https://httpbingo.org/post", json: %{hello: "world"}, verbose: true)

  Logs (some response headers and most of the body left out):

      [info] #1 > POST https://httpbingo.org/post
      #1 > accept: application/json
      #1 > content-type: application/json
      #1 > user-agent: req/0.8.0-rc.0
      #1 > {"hello":"world"}

      [info] #1 < 200 (212 ms)
      #1 < content-type: application/json; charset=utf-8
      #1 < content-length: 779

      [info] #1 < {
      #1 <   "args": {},
      ...
      #1 < (779 bytes, 213 ms total)

  ReqVerbose runs after Req's built-in steps, so it logs the request as Req hands
  it to the adapter: with the headers added by `:auth` and `:aws_sigv4`, and one
  numbered exchange for every retry and redirect hop. Headers the adapter adds
  itself, such as `host` and `content-length`, are not shown. Attach it after
  any other plugin whose changes you want to see.

  Output goes through `Logger`, so `@tag :capture_log` keeps it out of passing tests.

  ## Secrets

  URL userinfo is hidden. Known secret headers and URL parameters are hidden by
  name, also in the `location` header. Others are not, unless you add them with
  `:verbose_redact`. Bodies are logged as they are; `verbose_print: "Hh"` leaves
  them out. Req's own "redirecting to ..." debug line leaves out userinfo but
  prints the parameters in full; `redirect_log_level: false` turns it off. Keep
  this to development and tests.

  ## Request Options

    * `:verbose` - if `true`, logs each exchange. Defaults to `false`.

    * `:verbose_print` - what to log, as in HTTPie: `H` request headers, `B`
      request body, `h` response headers, `b` response body. Defaults to `"HBhb"`.

    * `:verbose_level` - the `Logger` level. Defaults to `:info`. Phoenix sets
      the test log level to `:warning`, so use `verbose_level: :warning` there.

    * `:verbose_body_limit` - how many bytes of each body to log. Defaults to
      `2000`. Compressed bodies are never shown.

    * `:verbose_redact` - names of headers and URL parameters to hide, on top of
      `#{inspect(@redact)}`. Case does not matter. A list given per request
      replaces one given to `attach/2`.
  """

  require Logger

  @defaults %{
    verbose: false,
    verbose_print: "HBhb",
    verbose_level: :info,
    verbose_body_limit: 2000,
    verbose_redact: []
  }

  @doc """
  Attaches to the request. Options given here apply to every request.
  """
  @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = req, options \\ []) do
    req
    |> Req.Request.register_options(Map.keys(@defaults))
    |> Map.update!(:request_steps, &Keyword.delete(&1, :verbose))
    |> Req.Request.append_request_steps(verbose: __MODULE__)
    |> Req.Request.merge_options(options)
  end

  @doc false
  def stream(%Req.Request{} = req, acc, fun, state, next) do
    if req.options[:verbose] do
      log_exchange(req, acc, fun, state, next)
    else
      next.(req, acc, fun, state)
    end
  end

  defp log_exchange(req, acc, fun, state, next) do
    ctx = context(req)
    log(ctx, ">", request_lines(req, ctx))

    wrapped = fn event, resp, acc, [body | state] ->
      body = observe(event, resp, body, ctx)
      {tag, resp, acc, state} = fun.(event, resp, acc, state)
      {tag, resp, acc, [body | state]}
    end

    {tag, resp, acc, [body | state]} = next.(req, acc, wrapped, [new_body([]) | state])
    finish(tag, resp, body, ctx)
    {tag, resp, acc, state}
  end

  defp context(req) do
    options =
      for {name, default} <- @defaults, into: %{} do
        {name, Req.Request.get_option(req, name, default)}
      end

    for {name, value} <- options, !valid?(name, value) do
      raise ArgumentError, "invalid #{inspect(name)}: #{inspect(value)}"
    end

    redact = @redact ++ Enum.map(options.verbose_redact, &String.downcase/1)
    names = Enum.map_join(redact, "|", &Regex.escape/1)

    Map.merge(options, %{
      redact: redact,
      secret_param: ~r/([?&#](?:#{names})=)[^&#]*/i,
      id: "##{System.unique_integer([:positive, :monotonic])}",
      started: System.monotonic_time(:millisecond)
    })
  end

  defp valid?(:verbose, value), do: is_boolean(value)
  defp valid?(:verbose_print, value), do: is_binary(value) and value =~ ~r/\A[HBhb]*\z/
  defp valid?(:verbose_level, value), do: value in Logger.levels()
  defp valid?(:verbose_body_limit, value), do: is_integer(value) and value >= 0
  defp valid?(:verbose_redact, value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  # Runs before later steps see the event: Req.Decompress removes content-encoding.
  defp observe({:headers, headers}, resp, _body, ctx) do
    status = "#{resp.status} (#{elapsed(ctx)})"
    log(ctx, "<", [status | section(ctx, "h", header_lines(headers, ctx))])
    new_body(Req.Response.get_header(resp, "content-encoding"))
  end

  # A step attached after this one can turn data into any term.
  defp observe({:data, data}, _resp, body, ctx) when is_binary(data) do
    add_data(body, data, ctx)
  end

  defp observe(_event, _resp, body, _ctx), do: body

  defp finish({:error, exception}, _resp, _body, ctx) do
    log(ctx, "!", ["#{Exception.message(exception)} (#{elapsed(ctx)})"])
  end

  # Nothing to summarise: an into: :self body goes to the caller, a cancelled
  # request got no response, and a redirect hop stops at the headers.
  defp finish(_tag, %{body: %Req.Response.Async{}}, _body, _ctx), do: :ok
  defp finish(_tag, %{status: nil}, _body, _ctx), do: :ok
  defp finish(:halt, _resp, %{size: 0}, _ctx), do: :ok

  defp finish(tag, _resp, body, ctx) do
    halted? = tag == :halt
    summary = "(#{body.size} bytes, #{if halted?, do: "halted, "}#{elapsed(ctx)} total)"
    log(ctx, "<", section(ctx, "b", body_lines(body, halted?)) ++ [summary])
  end

  defp request_lines(req, ctx) do
    method = String.upcase(to_string(req.method))
    headers = section(ctx, "H", header_lines(Req.get_headers_list(req), ctx))
    body = section(ctx, "B", request_body_lines(req, ctx))
    ["#{method} #{redact_url(to_string(req.url), ctx)}" | headers ++ body]
  end

  defp request_body_lines(%{body: nil}, _ctx), do: []

  defp request_body_lines(%{body: body} = req, ctx) when is_binary(body) or is_list(body) do
    req
    |> Req.Request.get_header("content-encoding")
    |> new_body()
    |> add_data(IO.iodata_to_binary(body), ctx)
    |> body_lines(false)
  end

  defp request_body_lines(_req, _ctx), do: ["(streamed body)"]

  defp section(ctx, letter, lines), do: if(ctx.verbose_print =~ letter, do: lines, else: [])

  defp header_lines(headers, ctx) do
    for {name, value} <- headers do
      [name, ": ", redact_header(String.downcase(name), value, ctx)]
    end
  end

  defp redact_header(name, value, ctx) do
    cond do
      name in ctx.redact -> "[REDACTED]"
      name == "location" -> redact_url(value, ctx)
      true -> value
    end
  end

  # Works on the raw bytes: parsing could change the URL or fail on a malformed one.
  defp redact_url(url, ctx) do
    url = Regex.replace(~r{\A((?:[^/?#]+:)?//)[^/?#]*@}, url, "\\1[REDACTED]@")
    Regex.replace(ctx.secret_param, url, "\\1[REDACTED]")
  end

  defp new_body(encodings), do: %{size: 0, kept: "", encodings: encodings -- ["", "identity"]}

  # Appending copies the slice, so a large chunk is not kept alive by it.
  defp add_data(body, data, ctx) do
    room = min(ctx.verbose_body_limit - byte_size(body.kept), byte_size(data))
    kept = body.kept <> binary_part(data, 0, room)
    %{body | size: body.size + byte_size(data), kept: kept}
  end

  defp body_lines(%{size: 0}, _halted?), do: []

  defp body_lines(%{encodings: [_ | _] = encodings}, _halted?) do
    ["(#{Enum.join(encodings, ", ")}-encoded body)"]
  end

  defp body_lines(%{size: size, kept: kept}, halted?) do
    truncated? = size > byte_size(kept)

    text =
      case :unicode.characters_to_binary(kept) do
        # A cut can split a multi-byte character; keep what comes before it.
        {:incomplete, text, _rest} when truncated? or halted? -> text
        text -> text
      end

    if is_binary(text) and String.printable?(text) do
      split_lines(text) ++ if(truncated?, do: ["(truncated)"], else: [])
    else
      ["(binary body)"]
    end
  end

  defp split_lines(text) do
    case text |> String.replace("\r\n", "\n") |> String.trim_trailing("\n") do
      "" -> []
      text -> String.split(text, "\n")
    end
  end

  defp elapsed(ctx), do: "#{System.monotonic_time(:millisecond) - ctx.started} ms"

  defp log(ctx, direction, lines) do
    lines = for line <- lines, do: [ctx.id, " ", direction, " ", line]
    Logger.log(ctx.verbose_level, Enum.intersperse(lines, "\n"))
  end
end
