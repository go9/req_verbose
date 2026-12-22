# ReqVerbose

A [Req](https://github.com/wojtekmach/req) plugin that logs the HTTP exchange, like `curl -v`.

[Hex package](https://hex.pm/packages/req_verbose) | [Documentation](https://hexdocs.pm/req_verbose)

```elixir
req = Req.new() |> ReqVerbose.attach()
Req.post!(req, url: "https://httpbingo.org/post", json: %{hello: "world"}, verbose: true)
```

```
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
```

Every retry and redirect is its own numbered exchange. Headers added by Req's
steps (`:auth`, `:aws_sigv4`) show up, with known credentials redacted. Headers the
adapter adds itself, such as `host` and `content-length`, are not shown.

Known secret headers and URL parameters are hidden by name. Others are not, unless
you add them with `verbose_redact`. Bodies are logged as they are;
`verbose_print: "Hh"` leaves them out. Keep this to development and tests.

## Installation

Requires Req 0.8, which is still a release candidate, so ReqVerbose is one too:

```elixir
def deps do
  [
    {:req, "~> 0.8.0-rc.0"},
    {:req_verbose, "~> 0.1.0-rc.0"}
  ]
end
```

Logging is off until you pass `verbose: true`, so the dependency can stay in every
environment. With `only: [:dev, :test]`, a call to `ReqVerbose.attach/1` in `lib/`
makes a production build warn that it is undefined, and fails when it runs.

Options: `verbose_print`, `verbose_level`, `verbose_body_limit` and `verbose_redact`. See the `ReqVerbose` module docs.

## License

Apache 2.0, the same as Req.
