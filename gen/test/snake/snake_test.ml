(* Normalise.snake: words split at a lowercase-to-capital change and before
   the last capital of an acronym followed by a word (HTTPServer), but not
   before a one-letter suffix (IPv4, IPs), nor at a lone capital after one
   (DDoS). *)
let () =
  List.iter
    (fun s -> Printf.printf "%-18s %s\n" s (Openapi_gen.Normalise.snake s))
    [ "userId"; "userID"; "IDs"; "HTTPServer"; "XMLHttpRequest"; "APIKey"; "OAuth"; "ETag"; "URLs"; "missingUUIDs";
      "IPv4Range"; "gatewayIPv4"; "externalIPs"; "IPsAllowed"; "TLSv1.2"; "HTTPv2"; "DDoS"; "DDoSDynamicRule";
      "uniqASNs"; "getX"; "isA"; "aBC"; "snake_case"; "kebab-case" ]
