include Openapi_runtime
include Openapi_runner

let to_http ?user_agent ~auth op =
  to_http ~base_url:"https://example.com" ?user_agent ~auth op

let version = "1"

module Log = struct
  include Log

  let to_stderr e = to_stderr ~name:"both" e
end
