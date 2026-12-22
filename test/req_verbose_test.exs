defmodule ReqVerboseTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  defp capture(fun), do: capture_log([colors: [enabled: false]], fun)

  defp req(plug), do: Req.new(url: "http://example.test/", plug: plug, retry: false)

  defp verbose(plug, options \\ []) do
    capture(fn -> plug |> req() |> ReqVerbose.attach(verbose: true) |> Req.request(options) end)
  end

  defp verbose_stream(plug, fun, options \\ []) do
    capture(fn ->
      plug |> req() |> ReqVerbose.attach(verbose: true) |> Req.stream(nil, fun, options)
    end)
  end

  defp halt(_data, _resp, acc), do: {:halt, acc}

  defp ids(log), do: Regex.scan(~r/(#\d+) > /, log) |> Enum.map(&List.last/1) |> Enum.uniq()

  defp text(body), do: &Req.Test.text(&1, body)

  defp gzip(conn) do
    conn
    |> Plug.Conn.put_resp_header("content-encoding", "gzip")
    |> Plug.Conn.send_resp(200, :zlib.gzip("hello"))
  end

  describe "attach/2" do
    test "is off by default" do
      assert capture(fn -> text("hi") |> req() |> ReqVerbose.attach() |> Req.get!() end) == ""
    end

    test "options apply to every request and can be switched on per request" do
      log =
        capture(fn ->
          text("hi")
          |> req()
          |> ReqVerbose.attach(verbose_level: :debug, verbose_print: "b")
          |> Req.get!(verbose: true)
        end)

      assert log =~ "[debug]"
      assert log =~ "< hi"
      refute log =~ "user-agent"
    end

    test "attaching twice logs once" do
      log =
        capture(fn ->
          text("hi")
          |> req()
          |> ReqVerbose.attach()
          |> ReqVerbose.attach(verbose: true)
          |> Req.get!()
        end)

      assert length(ids(log)) == 1
    end

    test "rejects invalid options before sending the request" do
      plug = fn _conn -> flunk("request was sent") end

      for {option, value} <- [
            verbose: :yes,
            verbose_print: "x",
            verbose_level: :loud,
            verbose_body_limit: -1,
            verbose_redact: "authorization",
            verbose_redact: [:x_token]
          ] do
        assert_raise ArgumentError, ~r/#{option}/, fn ->
          verbose(plug, [{option, value}])
        end
      end
    end
  end

  describe "verbose: true" do
    test "logs the request and the response" do
      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        Req.Test.json(conn, %{echo: body})
      end

      log = verbose(plug, method: :post, json: %{a: 1})

      assert log =~ ~r/\[info\] (#\d+) > POST http:\/\/example.test\/\n\1 > /
      assert log =~ "> content-type: application/json\n"
      assert log =~ ~s(> {"a":1}\n)
      assert log =~ ~r/< 200 \(\d+ ms\)/
      assert log =~ "< content-type: application/json; charset=utf-8\n"
      assert log =~ ~S(< {"echo":"{\"a\":1}"})
      assert log =~ ~r/< \(20 bytes, \d+ ms total\)/
    end

    test "numbers each retry as its own exchange" do
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      plug = fn conn ->
        case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
          0 -> Plug.Conn.send_resp(conn, 503, "busy")
          _ -> Req.Test.text(conn, "ok")
        end
      end

      log = verbose(plug, retry: :transient, retry_delay: 0)

      assert [first, second] = ids(log)
      assert log =~ "#{first} < 503"
      assert log =~ "#{second} < ok"
    end

    test "numbers each redirect hop as its own exchange" do
      plug = fn
        %{request_path: "/"} = conn -> Req.Test.redirect(conn, to: "/next")
        conn -> Req.Test.text(conn, "landed")
      end

      log = verbose(plug)

      assert [first, second] = ids(log)
      assert log =~ "#{first} < location: /next"
      assert log =~ "#{second} > GET http://example.test/next"
      assert log =~ "#{second} < landed"
      refute log =~ "#{first} < (0 bytes"
    end

    test "logs transport errors" do
      log = verbose(&Req.Test.transport_error(&1, :closed))
      assert log =~ ~r/#\d+ ! socket closed \(\d+ ms\)/
    end

    test "logs a stream that the caller stops early" do
      log = verbose_stream(text("first chunk"), &halt/3)
      assert log =~ "< first chunk"
      assert log =~ "(11 bytes, halted,"
    end

    test "keeps a character split by a stopped stream readable" do
      log = verbose_stream(text("caf" <> <<0xC3>>), &halt/3)
      assert log =~ "< caf\n"
    end

    test "logs no summary for a request cancelled before the response" do
      log =
        verbose_stream(text("never"), &halt/3, method: :post, body: fn acc -> {:halt, acc} end)

      assert log =~ "> POST"
      refute log =~ "bytes,"
    end

    test "logs no summary when the adapter finishes without a response" do
      # Req.Finch returns :ok for a cancelled request, Req.Plug returns :halt.
      adapter = fn req, acc, _fun, state ->
        {:ok, %{Req.Response.new(status: nil) | request: req}, acc, state}
      end

      log = verbose(text("never"), adapter: adapter)
      assert log =~ "> GET"
      refute log =~ "bytes,"
    end

    test "leaves into: :self bodies to the caller" do
      log = verbose(text("async"), into: :self)
      assert log =~ "< 200"
      refute log =~ "bytes,"
    end
  end

  describe "redaction" do
    test "hides credentials by default" do
      log = verbose(text("hi"), auth: {:bearer, "s3cret"})
      assert log =~ "> authorization: [REDACTED]"
      refute log =~ "s3cret"

      log = verbose(text("hi"), headers: [x_auth_token: "t0ken"])
      assert log =~ "> x-auth-token: [REDACTED]"
      refute log =~ "t0ken"

      aws = [access_key_id: "AKID", secret_access_key: "SECRET", token: "SESSION", service: :s3]
      log = verbose(text("hi"), aws_sigv4: aws)
      assert log =~ "> x-amz-security-token: [REDACTED]"
      refute log =~ "SESSION"
    end

    test ":verbose_redact adds to the defaults" do
      log =
        verbose(text("hi"),
          auth: {:bearer, "s3cret"},
          headers: [x_token: "t0ken"],
          verbose_redact: ["X-Token"]
        )

      assert log =~ "> x-token: [REDACTED]"
      refute log =~ "s3cret"
    end

    test "hides secret parameters in the query and the fragment" do
      url = "http://example.test/a%20b?q=milk&api_key=s3cret&n=1#access_token=t0ken&x=%2F"
      log = verbose(text("hi"), url: url)
      assert log =~ "/a%20b?q=milk&api_key=[REDACTED]&n=1#access_token=[REDACTED]&x=%2F\n"
    end

    test "matches parameter names whole and in any case" do
      log = verbose(text("hi"), url: "/?API_Key=s3cret&monkey=1&keyword=x&key=s3cret")
      assert log =~ "/?API_Key=[REDACTED]&monkey=1&keyword=x&key=[REDACTED]\n"
    end

    test "hides secret parameters in the location header" do
      for location <- ["http://other.test/cb?token=", "/cb?a=1&token=", "/cb#token=", "?token="] do
        plug = fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", location <> "s3cret&b=2")
          |> Plug.Conn.send_resp(302, "")
        end

        log = verbose(plug, redirect: false)
        assert log =~ "< location: #{location}[REDACTED]&b=2\n"
      end

      log = verbose(text("hi"), headers: [location: "/cb?token=s3cret"])
      assert log =~ "> location: /cb?token=[REDACTED]\n"
    end

    test "hides userinfo in the location header" do
      for {location, logged} <- [
            {"https://user:s3cret@a.test/x", "https://[REDACTED]@a.test/x"},
            {"//user:s3cret@a.test/x", "//[REDACTED]@a.test/x"},
            {"https://user:s3:cr@et@a.test", "https://[REDACTED]@a.test"},
            {"https://u:p&key=x@a.test/?token=t&b=2",
             "https://[REDACTED]@a.test/?token=[REDACTED]&b=2"},
            {"https://a.test/@me?to=b@c.test#d@e", "https://a.test/@me?to=b@c.test#d@e"},
            {"https://a.test?to=b@c.test", "https://a.test?to=b@c.test"},
            {"https://a.test#b@c.test", "https://a.test#b@c.test"},
            {"/a//b@c.test", "/a//b@c.test"},
            {"a//b@c.test", "a//b@c.test"}
          ] do
        log = verbose(text("hi"), headers: [location: location])
        assert log =~ "> location: #{logged}\n"
      end
    end

    test ":verbose_redact adds URL parameters, taken literally" do
      log =
        verbose(text("hi"), url: "/?Pin.Code=1234&pinXcode=5&sig=6", verbose_redact: ["pin.code"])

      assert log =~ "/?Pin.Code=[REDACTED]&pinXcode=5&sig=[REDACTED]\n"
    end

    test "accepts malformed URLs" do
      for {location, logged} <- [
            {"/?token=%zz&a=%", "/?token=[REDACTED]&a=%"},
            {"/?token&key=&&=x", "/?token&key=[REDACTED]&&=x"},
            {"/?token=a&token=b?c=d", "/?token=[REDACTED]&token=[REDACTED]"},
            {"/?a=1&token=" <> <<255>>, "/?a=1&token=[REDACTED]"}
          ] do
        log = verbose(text("hi"), headers: [location: location])
        assert log =~ "> location: #{logged}\n"
      end
    end
  end

  describe "bodies" do
    test "summarises compressed bodies, with or without decompression" do
      log = verbose(&gzip/1, method: :post, body: "hi", compress_body: true)
      assert log =~ "> (gzip-encoded body)"
      assert log =~ "< (gzip-encoded body)"

      log = verbose(&gzip/1, compressed: true)
      assert log =~ "< (gzip-encoded body)"
    end

    test "summarises binary bodies, including invalid UTF-8" do
      assert verbose(&Plug.Conn.send_resp(&1, 200, <<0, 255>>)) =~ "< (binary body)\n"
      assert verbose(text("hello" <> <<195>>)) =~ "< (binary body)\n"
    end

    test "summarises streamed request bodies" do
      log = verbose(text("ok"), method: :post, body: Stream.map(["a"], & &1))
      assert log =~ "> (streamed body)"
    end

    test "passes on data that a later step decoded" do
      decode = fn req, acc, fun, state, next ->
        fun = fn
          {:data, data}, resp, acc, state -> fun.({:data, %{decoded: data}}, resp, acc, state)
          event, resp, acc, state -> fun.(event, resp, acc, state)
        end

        next.(req, acc, fun, state)
      end

      req =
        text("hi")
        |> req()
        |> ReqVerbose.attach(verbose: true)
        |> Req.Request.append_request_steps(decode: decode)

      collect = fn data, _resp, acc -> {:cont, [data | acc]} end
      log = capture(fn -> send(self(), Req.stream(req, [], collect)) end)

      assert_received {:ok, _resp, [%{decoded: "hi"}]}
      assert log =~ "< 200"
    end

    test "splits CRLF lines" do
      log = verbose(text("a\r\nb\r\n"))
      assert log =~ ~r/< a\n#\d+ < b\n/
    end
  end

  describe "options" do
    test ":verbose_print picks the sections" do
      log = verbose(text("hi"), verbose_print: "b")
      refute log =~ "user-agent"
      refute log =~ "content-type"
      assert log =~ "< hi"
    end

    test ":verbose_body_limit truncates without splitting a character" do
      log = verbose(text("añb"), verbose_body_limit: 2)
      assert log =~ "< a\n"
      assert log =~ "< (truncated)\n"
      assert log =~ "(4 bytes,"
    end

    test ":verbose_body_limit of 0 logs only the size" do
      log = verbose(text("hello"), verbose_body_limit: 0)
      assert log =~ ~r/#\d+ < \(truncated\)\n#\d+ < \(5 bytes/
    end
  end
end
